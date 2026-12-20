import Foundation
import Observation
import os
import UserNotifications
import WatchConnectivity
import WatchKit

/// Where the Watch's stack can be.
enum Screen: Hashable {
    case requests
    case request(String)
    case note
    case call
}

/// What the Watch's screens hold. The iPhone is the relay: it holds the JARVIS sign-in and the
/// signing key, so every read, note and answer goes through `WatchPhoneLink`, and nothing is
/// shown as done before the phone says the server took it.
@MainActor @Observable
final class WatchModel {
    static let shared = WatchModel(link: WatchPhoneLink(session: WCSession.isSupported() ? WCSession.default : nil),
                                   defaults: .standard)

    /// How often the Watch asks the phone for its snapshot while it is showing. The phone pushes
    /// a change only while iOS runs it (the foreground, or a call), so an asked-for read is
    /// what keeps a raised wrist current.
    static let pollInterval: Duration = .seconds(30)
    /// At most this many arrivals are told at once, newest first: the first snapshot after an
    /// install can carry a whole backlog.
    static let announceLimit = 3

    private static let selectedKey = "watch.selectedSession"
    private static let tokenKey = "watch.pushToken"
    private static let log = Logger(subsystem: "com.enriquecodes.jarvis.watchkitapp", category: "watch")

    @ObservationIgnored private let link: WatchPhoneLink
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storeURL: URL
    @ObservationIgnored private let outboxURL: URL
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var saidHello = false
    /// The PushKit token that rode on the hello the phone answered. Until it is the current one,
    /// a tick says hello again instead of only asking for the snapshot.
    @ObservationIgnored private var acknowledgedToken: String?
    @ObservationIgnored private var categories: [String: UNNotificationCategory] = [:]

    /// The chats a note can go to, the most recently used first.
    private(set) var sessions: [WatchSession] = []
    /// False when the phone has no JARVIS sign-in.
    private(set) var signedIn = true
    /// False until the phone's first snapshot.
    private(set) var hasSnapshot = false
    /// The link finished activating, so `isReachable` means something.
    private(set) var linkReady = false
    /// The iPhone app can take a message now.
    private(set) var isReachable = false
    private(set) var store = WatchRequestsStore()
    private(set) var outbox = WatchVoiceNoteOutbox()
    /// The chat a voice note goes to: the one the home list marks.
    private(set) var selectedSessionID: String?
    /// The Watch's PushKit token, once APNs gave one.
    private(set) var pushToken: String?
    var stack: [Screen] = []
    /// The note being written, kept here so it survives its screen closing.
    var noteDraft = ""
    /// Why the phone did not send the note in the draft, in its words. Shown with it.
    var noteFailure: String?
    /// One line about what became of the last call, note or answer that did not go as hoped.
    var notice: String?

    init(link: WatchPhoneLink, defaults: UserDefaults) {
        self.link = link
        self.defaults = defaults
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        storeURL = support.appendingPathComponent("watch-requests.json")
        outboxURL = support.appendingPathComponent("watch-outbox.json")
        store = WatchRequestsStore.load(from: storeURL) ?? WatchRequestsStore()
        outbox = WatchVoiceNoteOutbox.load(from: outboxURL) ?? WatchVoiceNoteOutbox()
        selectedSessionID = defaults.string(forKey: Self.selectedKey)
        pushToken = defaults.string(forKey: Self.tokenKey)
    }

    // MARK: Lifecycle

    /// At launch: the link, and the alert permission for requests.
    func start() {
        link.onActivated = { [weak self] in self?.linkReady = true }
        link.onMessage = { [weak self] message in self?.receive(message) }
        link.onReachability = { [weak self] reachable in self?.reachabilityChanged(reachable) }
        link.activate()
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    /// Nothing to show: the phone has no sign-in, or JARVIS has no chat and nothing is waiting.
    var hasNoData: Bool { !signedIn || (sessions.isEmpty && store.requests.isEmpty) }

    /// No snapshot yet, and one may still be on its way: the home shows a spinner, not "no data".
    var isWaitingForPhone: Bool { !hasSnapshot && (isReachable || !linkReady) }

    /// The app came to the front: read now, and again on a cadence, while it shows.
    func becameActive() {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.greetOrFetch()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    func wentBackground() {
        poll?.cancel()
        poll = nil
    }

    private func reachabilityChanged(_ reachable: Bool) {
        isReachable = reachable
        guard reachable else { return }
        Task {
            await greetOrFetch()
            await sendHeldNotes()
        }
    }

    /// Says hello until the phone answers one carrying the Watch's current PushKit token (the
    /// first hello of a launch carries it, when APNs has given one); after that, just asks for
    /// the snapshot.
    private func greetOrFetch() async {
        guard isReachable else { return }
        if saidHello, acknowledgedToken == pushToken {
            await fetch()
            return
        }
        await hello()
    }

    /// The phone's snapshot is its word that it took the token.
    private func hello() async {
        let token = pushToken
        do {
            let reply: WatchMessage? = try await link.send(.hello(watchToken: token))
            if case .snapshot(let snapshot)? = reply { apply(snapshot) }
            saidHello = true
            acknowledgedToken = token
        } catch {
            // Out of reach after all: hello is said again when it is back.
            Self.log.error("hello failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func fetch() async {
        guard isReachable else { return }
        do {
            let reply: WatchMessage? = try await link.send(.fetch)
            if case .snapshot(let snapshot)? = reply { apply(snapshot) }
        } catch {
            // The last snapshot stays on screen.
            Self.log.error("read failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: What the phone sends

    private func receive(_ message: WatchMessage) {
        switch message {
        case .snapshot(let snapshot): apply(snapshot)
        case .voiceNoteResult(let id, let outcome): flushed(id: id, outcome: outcome)
        case .answerResult(let requestID, _, let outcome):
            store.settle(requestID, with: outcome)
            store.save(to: storeURL)
        case .callState(let state): WatchCallCenter.shared.mirror(state)
        case .hello, .fetch, .voiceNote, .answer, .call: break
        }
    }

    func apply(_ snapshot: WatchSnapshot) {
        hasSnapshot = true
        signedIn = snapshot.signedIn
        sessions = snapshot.sessions
        if !sessions.contains(where: { $0.id == selectedSessionID }) { select(sessions.first, quietly: true) }
        let arrivals = store.arrivals(in: snapshot.requests)
        store.apply(snapshot.requests)
        store.save(to: storeURL)
        registerCategories(for: store.requests)
        WatchCallCenter.shared.mirror(snapshot.call)
        announce(arrivals)
    }

    /// Makes sure the system knows a category for every set of choices the list holds.
    private func registerCategories(for requests: [WatchRequest]) {
        var fresh = false
        for request in requests {
            let category = RequestNotifications.category(for: request)
            if categories[category.identifier] == nil {
                categories[category.identifier] = category
                fresh = true
            }
        }
        if fresh { UNUserNotificationCenter.current().setNotificationCategories(Set(categories.values)) }
    }

    /// A new request is told with a notification carrying its choices.
    private func announce(_ arrivals: [WatchRequest]) {
        for request in arrivals.prefix(Self.announceLimit) { RequestNotifications.post(request) }
    }

    // MARK: Voice notes

    var selectedSession: WatchSession? { sessions.first { $0.id == selectedSessionID } }

    /// Marks the chat a note goes to.
    func select(_ session: WatchSession?, quietly: Bool = false) {
        selectedSessionID = session?.id
        if let session { defaults.set(session.id, forKey: Self.selectedKey) }
        else { defaults.removeObject(forKey: Self.selectedKey) }
        if !quietly { WKInterfaceDevice.current().play(.click) }
    }

    /// One tap on the mic: the note screen with its field focused. Nothing is recorded here;
    /// the keyboard's own dictation is the owner's to start.
    func openNote() {
        guard selectedSession != nil else { return }
        WKInterfaceDevice.current().play(.start)
        stack.append(.note)
    }

    /// Sends the draft to the marked chat through the phone. A phone out of reach keeps it.
    func sendNote() {
        guard let session = selectedSession else { return }
        let transcript = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { return }
        noteFailure = nil
        guard isReachable else {
            keep(WatchVoiceNote(transcript: transcript, session: session))
            return
        }
        let note = WatchVoiceNote(transcript: transcript, session: session)
        Task {
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                switch Self.sentOutcome(reply) {
                case .sent:
                    noteDraft = ""
                    closeNote()
                    WKInterfaceDevice.current().play(.success)
                case .failed(let reason):
                    noteFailure = reason
                    WKInterfaceDevice.current().play(.failure)
                }
            } catch {
                keep(note)
            }
        }
    }

    func cancelNote() {
        noteDraft = ""
        noteFailure = nil
        closeNote()
    }

    private func closeNote() {
        if stack.last == .note { stack.removeLast() }
    }

    /// The phone is out of reach: the note waits here, and leaves when the phone is back.
    private func keep(_ note: WatchVoiceNote) {
        guard outbox.enqueue(note) else {
            noteFailure = String(localized: "iPhone not in reach — too many notes are waiting.")
            WKInterfaceDevice.current().play(.failure)
            return
        }
        outbox.save(to: outboxURL)
        noteDraft = ""
        noteFailure = nil
        closeNote()
        notice = String(localized: "iPhone not in reach — kept, sending when it is.")
        WKInterfaceDevice.current().play(.notification)
    }

    /// What the phone said about a note the Watch wrote down. A refusal keeps the note where it
    /// waited, with the phone's sentence on it, until the owner takes it back or drops it.
    private func flushed(id: String, outcome: WatchSendOutcome) {
        guard case .failed(let reason) = outcome else {
            outbox.remove(id: id)
            outbox.save(to: outboxURL)
            return
        }
        outbox.refuse(id: id, reason: reason)
        outbox.save(to: outboxURL)
        notice = reason
        WKInterfaceDevice.current().play(.failure)
    }

    /// Takes a waiting note back into the draft, where it can be changed, sent again or dropped.
    func editHeldNote(_ id: String) {
        guard let taken = outbox.take(id: id) else { return }
        outbox.save(to: outboxURL)
        noteDraft = taken.note.transcript
        noteFailure = taken.refusal
        WKInterfaceDevice.current().play(.click)
    }

    private func sendHeldNotes() async {
        // A note the phone refused waits for the owner; the rest go, oldest first.
        for note in outbox.unsent {
            guard isReachable else { return }
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                flushed(id: note.id, outcome: Self.sentOutcome(reply))
            } catch {
                // Out of reach again: the rest stay kept.
                return
            }
        }
    }

    /// No word from the phone is no verdict: the note is not shown as sent.
    private static func sentOutcome(_ reply: WatchMessage?) -> WatchSendOutcome {
        guard case .voiceNoteResult(_, let outcome)? = reply else {
            return .failed(String(localized: "The note was not sent."))
        }
        return outcome
    }

    // MARK: Requests

    /// Sends the owner's answer through the phone and records its verdict. Out of reach, the
    /// request stays with that said. Nothing is shown as sent before the phone says the server
    /// took it.
    @discardableResult
    func answer(_ request: WatchRequest, choice: WatchRequest.Choice) async -> WatchAnswerOutcome? {
        store.markSending(request.id)
        // A notification's action can cold-launch the app before the link finished activating:
        // reachability is not known until it has.
        await link.whenActivated()
        guard isReachable else {
            hold(request.id)
            WKInterfaceDevice.current().play(.failure)
            return nil
        }
        do {
            let reply: WatchMessage? = try await link.send(.answer(requestID: request.id, choiceID: choice.id))
            let outcome: WatchAnswerOutcome
            if case .answerResult(_, _, let verdict)? = reply { outcome = verdict }
            else { outcome = .failed(String(localized: "The phone did not answer.")) }
            store.settle(request.id, with: outcome)
            store.save(to: storeURL)
            switch outcome {
            case .sent: WKInterfaceDevice.current().play(.success)
            case .resolvedElsewhere: WKInterfaceDevice.current().play(.click)
            case .failed, .uncertain: WKInterfaceDevice.current().play(.failure)
            }
            return outcome
        } catch {
            hold(request.id)
            WKInterfaceDevice.current().play(.failure)
            return nil
        }
    }

    private func hold(_ requestID: String) {
        store.hold(requestID, note: String(localized: "iPhone not in reach — answer on iPhone."))
        store.save(to: storeURL)
    }

    /// A tapped request notification: the body opens the request; an action answers it in
    /// place, then tells how it went. Dismissing it is none of those: nothing is read, asked
    /// or said.
    func handleNotification(requestID: String?, action: String) async {
        guard let requestID, action != UNNotificationDismissActionIdentifier else { return }
        // A cold start may have nothing but the file: read first, so the tap finds its request.
        if !hasSnapshot {
            await link.whenActivated()
            await fetch()
        }
        if action == UNNotificationDefaultActionIdentifier {
            openRequest(requestID)
            return
        }
        guard let request = store.requests.first(where: { $0.id == requestID }),
              let choice = request.choices.first(where: { $0.id == action }) else {
            RequestNotifications.postOutcome(.resolvedElsewhere, title: String(localized: "Requests"))
            return
        }
        let outcome = await answer(request, choice: choice)
        RequestNotifications.postOutcome(outcome, title: request.kind.label)
    }

    /// Opens the request a notification told of.
    func openRequest(_ id: String) { stack = [.requests, .request(id)] }

    // MARK: Calls

    /// The Watch answered its ring. The phone takes the same answer action its own screen
    /// drives; its reply names the call it holds, and its mirror says the rest.
    func watchAnswered(callID: String) {
        Task {
            // The VoIP push can cold-launch the app for the ring, and the owner can answer before
            // the link finished activating: until it has, a send is refused as not activated.
            await link.whenActivated()
            do {
                let reply: WatchMessage? = try await link.send(.call(.answer(callID: callID)))
                guard case .callState(let state)? = reply, let id = state.callID, id == callID, !state.isEnded else {
                    WatchCallCenter.shared.phoneDeclinedAnswer(callID: callID)
                    return
                }
                // The phone still says "ringing" while it takes the answer: that is not mirrored
                // over the Watch's own "connecting". A call already up is.
                if state.isUp { WatchCallCenter.shared.mirror(state) }
            } catch {
                WatchCallCenter.shared.phoneOutOfReach(callID: callID)
            }
        }
    }

    /// The owner hung up, or declined, on the Watch: the phone's call ends the same way, and
    /// its mirror of that follows.
    func watchEnded(callID: String) {
        Task {
            do {
                let _: WatchMessage? = try await link.send(.call(.end(callID: callID)))
            } catch {
                notice = String(localized: "iPhone not in reach — the call may still be up on iPhone.")
            }
        }
    }

    /// The Watch's mute button drives the phone's own mute; its mirror shows the result.
    func setCallMuted(callID: String, muted: Bool) {
        Task {
            do {
                let reply: WatchMessage? = try await link.send(.call(.mute(callID: callID, muted: muted)))
                if case .callState(let state)? = reply { WatchCallCenter.shared.mirror(state) }
            } catch {
                notice = String(localized: "iPhone not in reach.")
            }
        }
    }

    /// PushKit gave the Watch a token: the phone registers it with the bridge. Launch's hello
    /// carries it; a token that arrives later is said at once, and again on each tick until the
    /// phone has answered it.
    func pushTokenUpdated(_ token: String) {
        pushToken = token
        defaults.set(token, forKey: Self.tokenKey)
        guard saidHello, isReachable else { return }
        Task { await hello() }
    }
}
