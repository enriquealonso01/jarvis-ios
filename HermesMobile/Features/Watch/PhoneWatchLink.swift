import Combine
import Foundation
import UIKit
import WatchConnectivity

/// The slice of `WCSession` the link uses, so a test can stand in for the Watch.
@MainActor
protocol WatchLinkSession: AnyObject {
    var isReachable: Bool { get }
    /// A paired Watch with this app installed. Only an activated session answers truly.
    var hasWatch: Bool { get }
    /// Takes `delegate`, then activates.
    func activate(delegate: WCSessionDelegate)
    /// `message` reaches the Watch now, or the completion says why it did not.
    func send(_ message: [String: Any], completion: @escaping ((any Error)?) -> Void)
    /// Delivered when the Watch is next in reach, in order; nothing replaces it.
    func queue(_ message: [String: Any])
    /// The last state of its kind: a later one replaces it while both wait.
    func keepLatest(_ message: [String: Any])
}

extension WCSession: WatchLinkSession {
    var hasWatch: Bool { isPaired && isWatchAppInstalled }

    func activate(delegate: WCSessionDelegate) {
        self.delegate = delegate
        activate()
    }

    func send(_ message: [String: Any], completion: @escaping ((any Error)?) -> Void) {
        sendMessage(message, replyHandler: nil, errorHandler: completion)
    }

    func queue(_ message: [String: Any]) { transferUserInfo(message) }

    func keepLatest(_ message: [String: Any]) { try? updateApplicationContext(message) }
}

/// The phone's half of the Watch link. The phone is the relay: it holds the JARVIS sign-in and
/// the signing key, so it reads for the Watch, submits its voice notes, answers its requests and
/// steers its call, and sends back what the server said. Started from `PushAppDelegate`.
///
/// It reads on a cadence for as long as iOS runs the app: in the foreground; while a call keeps
/// it alive in the background; and in the moments a wake gives it, such as the ring that wakes
/// it (the socket #902 lost is opened again for the read). A suspended app reads nothing and an
/// alert push does not wake its code, so a Watch that is not showing is woken for a request it
/// has not heard of, and otherwise gets the latest state when it comes back. The Watch's own
/// `hello` and `fetch` are one read each.
///
/// Nothing is read until a Watch is known (`watchKnown`). A phone without one is still a relay,
/// ready to answer, but opens no socket to the host or the bridge on a cadence.
@MainActor
final class PhoneWatchLink: NSObject, WCSessionDelegate {
    static let shared = PhoneWatchLink(link: WCSession.isSupported() ? WCSession.default : nil)

    /// How often the app reads the Watch's snapshot while iOS runs it.
    static let pollInterval: Duration = .seconds(15)
    /// The Watch's list holds at most this many chats, the most recently used.
    static let sessionLimit = 40
    /// How many transcript pages a chat is read back for its last messages: one holds a hundred
    /// rows, and a turn of many tool calls can fill it.
    static let chatPageLimit = 3
    /// At most this many of the Watch's trace lines are kept from one message, each cut to this
    /// length: the log keeps 500 entries a day, and the Watch's must not crowd out the phone's.
    static let watchLogBatchLimit = 40
    static let watchLogLineLimit = 200

    private let link: (any WatchLinkSession)?
    private let makeClient: @MainActor () -> (any BotTransport)?
    private let approvals: JarvisApprovalsStore
    private let calls: CallManager
    /// Hands the Watch's sleep word, and the day it was read for, to the bridge. Injected so a
    /// test never reaches a server.
    private let forwardReadiness: @MainActor (WatchReadiness, String) async -> Bool
    /// Sends a recorded note to a new chat, as the phone's own Quick Voice does.
    private let openNewChat: @MainActor (Data) async -> QuickVoiceSender.Delivery
    /// The words in a recorded reply, heard on its chat's Profile.
    private let hear: @MainActor (Data, String) async -> QuickVoiceSender.Heard
    /// Where a reply's clip is kept, for its bubble to play.
    private let voiceNotes: VoiceNoteLocalStore
    private var clips: WatchClipLedger
    private let watcher = AllSessionsRequestWatcher()
    private var loop: Task<Void, Never>?
    /// `start()` ran and `stop()` has not ended it.
    private var started = false
    /// A Watch sent a message since launch.
    private var heardFromWatch = false
    private var callObservation: AnyCancellable?
    /// What the Watch last heard, so an unchanged snapshot is not sent again.
    private var sentSnapshot: WatchSnapshot?
    /// The chats of the last read that reached the host. A read that fails (the phone woken in
    /// a pocket, a slow network) sends these again rather than an empty list: an empty list
    /// left the Watch with no chat to send to, and in build 125 with nothing that worked.
    private var lastReadSessions: [WatchSession] = []

    /// True while the cadence reads run: once a Watch is known, and only then.
    var isReading: Bool { loop != nil }

    /// A Watch is known: the session reports one paired with this app installed, or one has
    /// sent a message since launch.
    private var watchKnown: Bool { link?.hasWatch == true || heardFromWatch }

    init(link: (any WatchLinkSession)? = nil,
         makeClient: @escaping @MainActor () -> (any BotTransport)? = PhoneWatchLink.liveClient,
         approvals: JarvisApprovalsStore = .shared, calls: CallManager = .shared,
         forwardReadiness: @escaping @MainActor (WatchReadiness, String) async -> Bool = PhoneWatchLink.postReadiness,
         openNewChat: @escaping @MainActor (Data) async -> QuickVoiceSender.Delivery = { await QuickVoiceSender.deliverAndTell($0) },
         hear: @escaping @MainActor (Data, String) async -> QuickVoiceSender.Heard = { await QuickVoiceSender.hear($0, profile: $1) },
         voiceNotes: VoiceNoteLocalStore = .shared, defaults: UserDefaults = .standard) {
        self.link = link
        self.makeClient = makeClient
        self.approvals = approvals
        self.calls = calls
        self.forwardReadiness = forwardReadiness
        self.openNewChat = openNewChat
        self.hear = hear
        self.voiceNotes = voiceNotes
        clips = WatchClipLedger(defaults: defaults)
        super.init()
    }

    /// The saved JARVIS sign-in's client; nil when the phone is not signed in.
    static func liveClient() -> (any BotTransport)? {
        guard let saved = try? BotConnectionStore().load(server: JarvisServer.address) else { return nil }
        return BotClient(http: HermesConnections.shared.connection(for: saved, server: JarvisServer.address))
    }

    // MARK: Lifecycle

    /// Starts the relay for every user: the link is activated and the call mirrored, so a Watch
    /// is answered whenever one appears. The cadence reads begin here only if a Watch is known,
    /// and otherwise the moment one is.
    func start() {
        guard !started else { return }
        started = true
        link?.activate(delegate: self)
        observeCalls()
        startLoop()
    }

    /// The loop ticks whenever the process runs, in the background too: iOS suspends a
    /// backgrounded app between its wakes, so nothing is read then, and whatever woke it (a
    /// call's push, the audio of a call up) gets the next read at once.
    private func startLoop() {
        guard started, loop == nil, watchKnown else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// A Watch is heard from: the reads begin, if the relay was started.
    private func noteWatch() {
        heardFromWatch = true
        startLoop()
    }

    /// Ends the reads: the loop leaves after the read it is on, and the call is not mirrored
    /// any more. Returns once the loop is gone, so nothing it started is left behind.
    func stop() async {
        started = false
        let running = loop
        loop = nil
        callObservation = nil
        running?.cancel()
        _ = await running?.value
    }

    /// Reads the Watch's snapshot and sends it when it changed since the Watch last heard one.
    /// Nothing is read until a Watch is known, whichever caller asks: the loop, a ring or an
    /// approval push.
    func refresh(force: Bool = false) async {
        guard watchKnown else { return }
        let previous = sentSnapshot
        let snapshot = await makeSnapshot()
        let changed = snapshot != sentSnapshot
        sentSnapshot = snapshot
        if force || changed { publish(snapshot, since: previous) }
    }

    /// One read for a Watch that asked: its reply is the snapshot, so nothing is pushed too.
    private func read() async -> WatchSnapshot {
        let snapshot = await makeSnapshot()
        sentSnapshot = snapshot
        return snapshot
    }

    private func reachabilityChanged() {
        guard link?.isReachable == true else { return }
        Task { await refresh(force: true) }
    }

    // MARK: What the Watch shows

    /// Everything the Watch's screens hold, as the phone reads it now. A host that cannot be
    /// asked leaves the snapshot short, never "signed out": that is about the phone.
    func makeSnapshot() async -> WatchSnapshot {
        var snapshot = WatchSnapshot(signedIn: true, call: calls.watchCallState)
        // The box is read alongside the host, and always before the merge: a JARVIS-box approval
        // reaches the Watch while no page has the store open.
        async let box: Void = approvals.refresh(force: false)
        if let client = makeClient() {
            defer { client.close() }
            do {
                try await client.connect()
                let read = await sessions(via: client)
                if !read.isEmpty { lastReadSessions = read }
                snapshot.sessions = read.isEmpty ? lastReadSessions : read
                await watcher.read(via: client)
            } catch {
                snapshot.sessions = lastReadSessions
                JarvisClientLog.record("watch", "read failed: \(HermesConnectionLog.reason(error)), "
                                       + "sent the last \(lastReadSessions.count) chats again")
            }
        } else {
            snapshot.signedIn = false
        }
        _ = await box
        snapshot.requests = WatchRequestsStore.newestFirst(approvals.pending.map(Self.boxRequest) + watcher.requests)
        return snapshot
    }

    /// The chats a voice note can go to: every Profile's first page, the most recently used
    /// first. Hidden chats (a bot's Bot Chat, a group room) stay off the list, as on the phone.
    private func sessions(via client: any BotTransport) async -> [WatchSession] {
        let roster = (try? await client.call(.profilesList(includeSessions: false)))?["profiles"].list ?? []
        var rows: [(session: WatchSession, lastActive: Double)] = []
        for profile in roster {
            guard let name = profile["id"].text, !name.isEmpty,
                  let page = try? await client.sessionPage(profile: name, offset: 0, archived: false) else { continue }
            for row in page.rows where row.hidden != true && !row.isRoomSession {
                let title = JarvisApprovals.firstText(row.title) ?? String(localized: "Untitled Session")
                rows.append((WatchSession(id: row.id, profile: name, title: title, preview: row.preview ?? ""),
                             row.lastActive ?? 0))
            }
        }
        return rows.sorted { $0.lastActive > $1.lastActive }.prefix(Self.sessionLimit).map(\.session)
    }

    /// A JARVIS box approval in the Watch's shape: the card's title and evidence, its buttons'
    /// words, and the line that says when a required box needs text the Watch cannot give.
    static func boxRequest(_ item: JarvisApproval) -> WatchRequest {
        let isAction = item.kind == .action
        let needsText = isAction && (item.input?.required ?? true)
        let choices: [WatchRequest.Choice] = isAction
            ? [.init(id: "deny", label: String(localized: "Dismiss")), .init(id: "approve", label: String(localized: "Submit"))]
            : [.init(id: "deny", label: String(localized: "Deny")), .init(id: "approve", label: String(localized: "Approve"))]
        return WatchRequest(
            id: WatchRequestID.box(item.id),
            kind: isAction ? .action : .approval,
            title: item.title,
            detail: item.evidence ?? "",
            subject: JarvisApprovalCard.signedLine(type: item.type, subject: item.subject),
            session: item.heading,
            choices: needsText ? Array(choices.prefix(1)) : choices,
            footer: needsText ? String(localized: "This action needs your text. Answer it on iPhone.") : nil,
            createdAt: item.createdAt,
            deadline: item.deadline)
    }

    // MARK: What the Watch asks

    /// Does what `message` asks and returns the reply, or nil when there is none.
    func handle(_ message: WatchMessage) async -> WatchMessage? {
        // Whatever it says, a message from the Watch is proof of one.
        noteWatch()
        switch message {
        case .hello(let watchToken):
            if let watchToken, !watchToken.isEmpty { calls.registerWatchToken(watchToken) }
            return .snapshot(await read())
        case .fetch:
            return .snapshot(await read())
        case .voiceNote(let note):
            let (outcome, chosen) = await submitVoiceNote(note)
            return .voiceNoteResult(id: note.id, outcome: outcome, session: chosen)
        case .log(let lines):
            // The Watch's own trace, kept with the phone's log that goes to the box.
            for line in lines.prefix(Self.watchLogBatchLimit) {
                JarvisClientLog.record("watchapp", String(line.prefix(Self.watchLogLineLimit)))
            }
            return nil
        case .answer(let requestID, let choiceID):
            return .answerResult(requestID: requestID, choiceID: choiceID,
                                 outcome: await answer(requestID: requestID, choiceID: choiceID))
        case .call(let event):
            switch event {
            case .answer(let callID): calls.answerFromWatch(callID: callID)
            case .end(let callID): calls.endFromWatch(callID: callID)
            case .mute(let callID, let muted): calls.setMutedFromWatch(callID: callID, muted: muted)
            }
            return .callState(calls.watchCallState)
        case .readiness(let readiness, let day):
            // "unknown" is the Watch saying nothing, and a word read for another day says
            // nothing about today (nor does one a Watch on an older build sends without its
            // day): each is acknowledged so the Watch stops asking, and neither reaches the
            // bridge. Today is counted as the Watch counts it, from four in the morning.
            guard readiness != .unknown, let day, day == WatchReadiness.dayKey(for: Date()) else {
                return .readinessResult(sent: true)
            }
            return .readinessResult(sent: await forwardReadiness(readiness, day))
        case .readChat(let session):
            return .chat(await readChat(session))
        case .snapshot, .voiceNoteResult, .answerResult, .callState, .readinessResult, .chat, .clipResult:
            // The phone's own words, echoed back.
            return nil
        }
    }

    /// Stores the Watch's sleep word on the bridge, stamped with the day it was read for, for
    /// the agents to read as context. True when the bridge took it; a phone without a sign-in,
    /// or a bridge that refused, says false and the Watch keeps the word to try again while its
    /// day lasts.
    static func postReadiness(_ readiness: WatchReadiness, day: String) async -> Bool {
        do {
            _ = try await JarvisCallEndpoints.bridgeRequest("watch/state", method: "POST",
                                                            body: ["state": readiness.rawValue, "day": day])
            return true
        } catch {
            JarvisClientLog.record("watch", "readiness not stored: \(HermesConnectionLog.reason(error))",
                                   path: "/bridge/watch/state")
            return false
        }
    }

    /// The end of `session`'s chat, read as the phone's own chat reads its history: the stored
    /// session's transcript pages, newest first, through the same projection. Reading resumes
    /// nothing on the host.
    func readChat(_ session: WatchSession) async -> WatchChat {
        func failed(_ reason: String) -> WatchChat { WatchChat(sessionID: session.id, failure: reason) }
        guard let client = makeClient() else { return failed(String(localized: "JARVIS is not signed in.")) }
        defer { client.close() }
        do {
            try await client.connect()
        } catch {
            JarvisClientLog.record("watch", "connect failed: \(HermesConnectionLog.reason(error))")
            return failed(String(localized: "JARVIS could not be reached."))
        }
        // Before the rows: a turn already over then has every row it saved in them.
        let live = (try? await client.call(.sessionActiveList))?["sessions"].list
        let isWorking = live.map { SessionRowAttentionState.hermesStates($0)[session.id] != nil }
        do {
            var rows: [BotJSON] = []
            var messages: [WatchChatMessage] = []
            for _ in 0..<Self.chatPageLimit {
                guard let page = try await client.sessionMessages(session.id, profile: session.profile, offset: rows.count) else {
                    return failed(String(localized: "The chat could not be opened."))
                }
                rows = page + rows
                messages = Self.chatMessages(rows, root: session.id)
                if messages.count >= WatchChat.messageLimit || page.count < HermesREST.transcriptPageSize { break }
            }
            return WatchChat(sessionID: session.id, messages: messages, isWorking: isWorking)
        } catch {
            JarvisClientLog.record("watch", "chat read failed: \(HermesConnectionLog.reason(error))")
            return failed(String(localized: "The chat could not be opened."))
        }
    }

    /// The owner's and JARVIS's messages in `rows`, as plain words. A row with nothing to read,
    /// such as one that only sent a file, is left out.
    static func chatMessages(_ rows: [BotJSON], root: String) -> [WatchChatMessage] {
        HermesTranscriptProjection.project(rows, root: root).messages.compactMap { message in
            let shown = HermesChatTurnCoordinator.displayed(message)
            guard let content = shown.content else { return nil }
            let role: WatchChatMessage.Role
            let text: String
            switch shown.role {
            case "user":
                role = .owner
                text = VoiceNoteText.transcript(from: content)
            case "assistant":
                role = .jarvis
                text = plainWords(content)
            default: return nil
            }
            guard !text.isEmpty else { return nil }
            return WatchChatMessage(id: shown.id, role: role, text: text,
                                    at: shown.timestamp.map(Date.init(timeIntervalSince1970:)))
        }
    }

    /// A reply as the Watch shows and speaks it: no Markdown marks, no `MEDIA:` paths, and a
    /// `jarvis-rich` or `jarvis-widget` block as the plain words it carries for a surface that
    /// cannot draw it.
    static func plainWords(_ markdown: String) -> String {
        var lines: [String] = []
        var block: [String]?
        for line in markdown.components(separatedBy: .newlines) {
            let bare = line.trimmingCharacters(in: .whitespaces)
            if let json = block {
                if bare.hasPrefix("```") {
                    lines += fallbackWords(json.joined(separator: "\n"))
                    block = nil
                } else {
                    block = json + [line]
                }
            } else if bare.hasPrefix("```jarvis-") {
                block = []
            } else if !bare.hasPrefix("MEDIA:") {
                lines.append(line)
            }
        }
        let text = lines.joined(separator: "\n").replacingOccurrences(of: "**", with: "")
        return SpeechTextNormalizer.normalizedAssistantText(text) ?? ""
    }

    private static func fallbackWords(_ json: String) -> [String] {
        let blocks = (try? JSONDecoder().decode(BotJSON.self, from: Data(json.utf8)))?["blocks"].list ?? []
        return blocks.compactMap { block in
            // A specialist's button carries the hand-over brief there: its label is what to read.
            let offer = block["props"]["buttons"].list?.first {
                RichContinuation.role(ofActionID: $0["id"].text ?? "") != nil
            }
            return offer?["label"].text ?? block["fallbackText"].text
        }
    }

    /// A note recorded on the Watch, and what to tell it: transcribed on the host, then into a new
    /// chat as the phone's own Quick Voice opens one, or, for a reply, into the chat it names. A
    /// clip taken before is never sent again; its result is, when this run of the app has it, and
    /// nothing is said while the first is still on its way.
    func takeClip(_ clip: WatchClip, audio: Data?) async -> WatchMessage? {
        noteWatch()
        let name = "clip \(clip.id.prefix(8))"
        JarvisClientLog.record("watch", "\(name) arrived: \(audio?.count ?? 0) bytes, "
                               + "\(clip.isAsk ? "ask" : "note") for \(clip.session == nil ? "a new chat" : "its chat")")
        if case .taken(let known) = clips.take(clip.id) {
            JarvisClientLog.record("watch", "\(name) was taken before: not sent again")
            return known.map(WatchMessage.clipResult)
        }
        let result: WatchClipResult
        if let audio, !audio.isEmpty {
            result = await send(clip, audio: audio)
        } else {
            result = WatchClipResult(id: clip.id, outcome: .failed(String(localized: "Nothing was recorded.")), isAsk: clip.isAsk)
        }
        clips.settle(result)
        switch result.outcome {
        case .sent:
            JarvisClientLog.record("watch", "\(name) sent to \(clip.session == nil ? "a new chat" : "its chat") "
                                   + "on \(result.session?.profile ?? "?")")
        case .failed(let reason):
            JarvisClientLog.record("watch", "\(name) not sent: \(reason) (may retry: \(result.mayRetry ? "yes" : "no"))")
        }
        return .clipResult(result)
    }

    private func send(_ clip: WatchClip, audio: Data) async -> WatchClipResult {
        func failed(_ reason: String, mayRetry: Bool) -> WatchClipResult {
            WatchClipResult(id: clip.id, outcome: .failed(reason), isAsk: clip.isAsk, mayRetry: mayRetry)
        }
        guard let session = clip.session else {
            let delivery = await openNewChat(audio)
            if case .failed(let reason) = delivery.outcome { return failed(reason, mayRetry: delivery.mayRetry) }
            // Its opening words name the chat until the host gives it a title.
            let chat = delivery.chat.map {
                WatchSession(id: $0.key, profile: $0.profile ?? JarvisBotRouting.generalProfile,
                             title: String(delivery.transcript.prefix(60)), preview: delivery.transcript)
            }
            return WatchClipResult(id: clip.id, outcome: .sent, session: chat, transcript: delivery.transcript, isAsk: clip.isAsk)
        }
        let words: String
        switch await hear(audio, session.profile) {
        case .words(let heard): words = heard
        case .nothing(let reason, let mayRetry): return failed(reason, mayRetry: mayRetry)
        }
        JarvisClientLog.record("watch", "clip \(clip.id.prefix(8)) transcribed")
        let (outcome, _) = await submitVoiceNote(WatchVoiceNote(id: clip.id, transcript: words, session: session,
                                                                createdAt: clip.recordedAt))
        // Whether a prompt that failed still reached JARVIS is not known: never sent again.
        if case .failed(let reason) = outcome { return failed(reason, mayRetry: false) }
        voiceNotes.save(audio, forMessageText: VoiceNoteText.message(transcript: words))
        return WatchClipResult(id: clip.id, outcome: .sent, session: session, transcript: words, isAsk: clip.isAsk)
    }

    /// Submits the Watch's transcript to its chat as the user's own message, the way Quick Voice
    /// sends a note, minus creating a chat: `session.resume`, then `prompt.submit`. A quick
    /// reply goes without the voice note's marker: it was tapped, not spoken. A note that names
    /// no chat (the Watch had none marked) goes to the phone's most recently used one, which is
    /// returned so the Watch can show it; nil when the note named its own.
    func submitVoiceNote(_ note: WatchVoiceNote) async -> (WatchSendOutcome, WatchSession?) {
        guard let client = makeClient() else { return (.failed(String(localized: "JARVIS is not signed in.")), nil) }
        defer { client.close() }
        do {
            try await client.connect()
        } catch {
            JarvisClientLog.record("quickVoice", "connect failed: \(HermesConnectionLog.reason(error))")
            return (.failed(String(localized: "JARVIS could not be reached.")), nil)
        }
        let newest = note.session == nil ? await sessions(via: client) : []
        guard let session = Self.destination(for: note, newestFirst: newest) else {
            JarvisClientLog.record("watch", "note named no chat and JARVIS has none")
            return (.failed(String(localized: "JARVIS has no chat to send this to yet.")), nil)
        }
        let chosen = note.session == nil ? session : nil
        if chosen != nil { JarvisClientLog.record("watch", "note named no chat: sent to the newest") }
        do {
            let resumed = try await client.call(.sessionResume(profile: session.profile, sessionID: session.id,
                                                               omitMessages: true))
            guard let runtime = resumed["session_id"].text, !runtime.isEmpty else {
                JarvisClientLog.record("quickVoice", "session.resume answered without its runtime id")
                return (.failed(String(localized: "The chat could not be opened.")), chosen)
            }
            let text = note.isSpoken ? VoiceNoteText.message(transcript: note.transcript) : note.transcript
            let submitted = try await client.call(.promptSubmit(sessionID: runtime, text: text))
            guard submitted["status"].text != "rejected" else {
                JarvisClientLog.record("quickVoice", "prompt.submit rejected")
                return (.failed(String(localized: "The note could not be sent.")), chosen)
            }
            return (.sent, chosen)
        } catch BotFailure.busyElsewhere {
            JarvisClientLog.record("quickVoice", "prompt.submit refused: busy elsewhere")
            return (.failed(BotFailure.busyElsewhere.localizedDescription), chosen)
        } catch {
            JarvisClientLog.record("quickVoice", "prompt.submit failed: \(HermesConnectionLog.reason(error))")
            return (.failed(String(localized: "The note could not be sent.")), chosen)
        }
    }

    /// The chat a Watch note goes to: the one it names, else the most recently used of
    /// `newestFirst` (the Watch's own list order); nil when there is none at all.
    static func destination(for note: WatchVoiceNote, newestFirst: [WatchSession]) -> WatchSession? {
        note.session ?? newestFirst.first
    }

    /// Sends the Watch's answer and reads the verdict. A box approval goes through the store,
    /// which signs it on this phone; a runtime request goes to its session's `approval.respond`
    /// without that chat being open. Nothing is reported as sent before the server said so.
    func answer(requestID: String, choiceID: String) async -> WatchAnswerOutcome {
        if let boxID = WatchRequestID.boxID(requestID) {
            guard let decision = JarvisApprovals.Decision(rawValue: choiceID) else { return .resolvedElsewhere }
            // The Watch saw it in a snapshot; a list this phone has not read yet can still hold it.
            if !approvals.pending.contains(where: { $0.id == boxID }) { await approvals.refresh() }
            guard let item = approvals.pending.first(where: { $0.id == boxID }) else { return .resolvedElsewhere }
            await approvals.decide(item, decision)
            // The bridge's own sentence for a refusal; a body without one leaves the card's words.
            if let refusal = approvals.refusal(for: boxID) {
                return .failed(refusal.detail ?? approvals.cardErrors[boxID]?.message ?? "")
            }
            if !approvals.pending.contains(where: { $0.id == boxID }) { return .sent }
            return approvals.cardErrors[boxID].map { WatchAnswerOutcome.failed($0.message) }
                ?? outcome(.uncertain, id: requestID)
        }
        guard let target = WatchRequestID.runtime(requestID),
              let choice = BotApprovalRequest.Choice(rawValue: choiceID) else { return .resolvedElsewhere }
        guard let client = makeClient() else { return .failed(String(localized: "JARVIS is not signed in.")) }
        defer { client.close() }
        do {
            try await client.connect()
        } catch {
            JarvisClientLog.record("watch", "connect failed: \(HermesConnectionLog.reason(error))")
            return .failed(String(localized: "JARVIS could not be reached."))
        }
        do {
            let reply = try await client.call(.approvalRespond(sessionID: target.sessionID, requestID: target.requestID,
                                                              choice: choice))
            // `resolved` counts what the host unblocked. Zero means the queue no longer held
            // this request; a missing, non-integer or negative count is no verdict at all.
            guard let resolved = reply["resolved"].integer, resolved >= 0 else { return outcome(.uncertain, id: requestID) }
            return outcome(resolved > 0 ? .answered : .alreadyResolved, id: requestID)
        } catch BotFailure.rejected(let code) {
            // The host replied, so the answer did not take: the same words the chat's card shows.
            // A pattern `catch` binds no `error`: the refusal is named here instead.
            let refusal = BotFailure.rejected(code)
            JarvisClientLog.record("watch", "approval refused: \(HermesConnectionLog.reason(refusal))")
            return .failed([401, 403, -32601].contains(code)
                ? refusal.localizedDescription
                : String(localized: "The server did not accept that response. The request is still waiting."))
        } catch {
            // The answer may have reached the host before the socket went: never "failed".
            JarvisClientLog.record("watch", "approval answer lost: \(HermesConnectionLog.reason(error))")
            return outcome(.uncertain, id: requestID)
        }
    }

    /// The phone's own sentences for a verdict, as the chat's card shows them.
    private func outcome(_ verdict: BotRequestResolution.Outcome, id: String) -> WatchAnswerOutcome {
        switch verdict {
        case .answered: return .sent
        case .alreadyResolved: return .resolvedElsewhere
        case .uncertain:
            return .uncertain(BotRequestResolution(requestID: id, outcome: .uncertain).message(.hermes))
        }
    }

    // MARK: Calls

    /// The phone's call as it changes, for the Watch's call screen, without the unchanged.
    /// A ring is a wake from the background: read again, so a Watch out of reach hears what is
    /// waiting while it rings.
    private func observeCalls() {
        callObservation = calls.watchCallUpdates
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                self.push(.callState(state))
                if state.state == "ringing" { Task { await self.refresh() } }
            }
    }

    // MARK: Sending

    /// The latest state of its kind: at once when the Watch is in reach, else when it is.
    private func push(_ message: WatchMessage) {
        guard let link else { return }
        let dictionary = message.dictionary
        if link.isReachable { link.send(dictionary) { _ in } } else { link.keepLatest(dictionary) }
    }

    /// A snapshot goes at once to a Watch in reach. One holding a request the Watch has not
    /// been told of is queued otherwise, which wakes a Watch that is not showing; the rest wait
    /// as the application context, which the Watch reads when it comes back.
    private func publish(_ snapshot: WatchSnapshot, since previous: WatchSnapshot?) {
        guard let link else { return }
        let dictionary = WatchMessage.snapshot(snapshot).dictionary
        if link.isReachable { link.send(dictionary) { _ in } }
        else if !snapshot.arrivals(since: previous).isEmpty { link.queue(dictionary) }
        else { link.keepLatest(dictionary) }
    }

    /// A result the Watch must get once its request arrives by a queue: at once when it is in
    /// reach, and by the queue when it is not, or left between the two.
    private func deliver(_ message: WatchMessage) {
        guard let link else { return }
        guard link.isReachable else {
            link.queue(message.dictionary)
            return
        }
        link.send(message.dictionary) { @Sendable [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.link?.queue(message.dictionary) }
        }
    }

    /// A file from the Watch, worked through in background time: the transfer may have woken the
    /// phone in a pocket. When iOS takes that time back the work goes on at the app's next run.
    private func received(_ clip: WatchClip, audio: Data?) async {
        var awake = UIBackgroundTaskIdentifier.invalid
        let endBackgroundTask = {
            guard awake != .invalid else { return }
            UIApplication.shared.endBackgroundTask(awake)
            awake = .invalid
        }
        awake = UIApplication.shared.beginBackgroundTask(withName: "jarvis.watch.clip") {
            Task { @MainActor in
                JarvisClientLog.record("watch", "clip \(clip.id.prefix(8)): background time ran out")
                endBackgroundTask()
            }
        }
        defer { endBackgroundTask() }
        guard let answer = await takeClip(clip, audio: audio) else { return }
        deliver(answer)
    }
}

// MARK: - WCSessionDelegate (the conformance is on the class)

extension PhoneWatchLink {
    /// Only once activated does the session say whether a Watch is paired with this app.
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: (any Error)?) {
        Task { @MainActor in self.startLoop() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    /// The Watch app was installed on a paired Watch while the phone ran.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.startLoop() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.reachabilityChanged() }
    }

    /// A message the Watch sent while the phone was in reach: answered through the reply.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        guard let parsed = WatchMessage(dictionary: message) else { replyHandler([:]); return }
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in
            // The Watch's message woke a backgrounded phone: without this iOS may suspend it
            // again before the host answered, and the Watch gets a timeout instead of its chats.
            let awake = UIApplication.shared.beginBackgroundTask(withName: "jarvis.watch") {}
            defer { if awake != .invalid { UIApplication.shared.endBackgroundTask(awake) } }
            reply(await self.handle(parsed)?.dictionary ?? [:])
        }
    }

    /// What the Watch queued while the phone was out of reach: its reply is queued back.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let parsed = WatchMessage(dictionary: userInfo) else { return }
        Task { @MainActor in
            let awake = UIApplication.shared.beginBackgroundTask(withName: "jarvis.watch") {}
            defer { if awake != .invalid { UIApplication.shared.endBackgroundTask(awake) } }
            guard let answer = await self.handle(parsed) else { return }
            self.deliver(answer)
        }
    }

    /// A note recorded on the Watch. The system deletes the file when this returns, so it is read
    /// here.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let clip = WatchClip(metadata: file.metadata, fileName: file.fileURL.lastPathComponent)
        let audio = try? Data(contentsOf: file.fileURL)
        Task { @MainActor in await self.received(clip, audio: audio) }
    }
}
