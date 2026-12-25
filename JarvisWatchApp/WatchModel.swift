import Foundation
import Observation
import os
import UserNotifications
import WatchConnectivity
import WatchKit
import WidgetKit

/// Where the Watch's stack can be.
enum Screen: Hashable {
    case requests
    case request(String)
    case note
    /// The marked chat.
    case chat
    case call
    case settings
}

/// What the Watch's screens hold. The iPhone is the relay: it holds the JARVIS sign-in and the
/// signing key, so every read, note and answer goes through `WatchPhoneLink`, and nothing is
/// shown as done before the phone says the server took it.
@MainActor @Observable
final class WatchModel {
    static let shared = WatchModel(link: WatchPhoneLink(session: WCSession.isSupported() ? WCSession.default : nil),
                                   defaults: .standard, sleep: WatchSleepReader())

    /// How often the Watch asks the phone for its snapshot while it is showing. The phone pushes
    /// a change only while iOS runs it (the foreground, or a call), so an asked-for read is
    /// what keeps a raised wrist current.
    static let pollInterval: Duration = .seconds(30)
    /// At most this many arrivals are told at once, newest first: the first snapshot after an
    /// install can carry a whole backlog.
    static let announceLimit = 3
    /// How long the note screen says a note went before it closes on its own.
    static let sentShowsFor: Duration = .seconds(1.2)
    /// And how long it says anything longer than that, which takes reading.
    static let lineShowsFor: Duration = .seconds(3)
    /// How long the note screen waits for the phone's word before it leaves the note to it: the
    /// phone transcribes the clip, asks which Bot owns it and opens the chat meanwhile.
    static let phonePatience: Duration = .seconds(60)
    /// How often opening the microphone is tried: a cold launch from the Action button can ask
    /// a moment before the system lets the app record.
    static let startTries = 4

    private static let selectedKey = "watch.selectedSession"
    private static let tokenKey = "watch.pushToken"
    private static let chatKey = "watch.chat"
    private static let readsAloudKey = "watch.readsAnswersAloud"
    private static let sleepAwareKey = "watch.sleepAware"
    private static let readinessDayKey = "watch.readiness.day"
    private static let readinessWordKey = "watch.readiness.word"
    private static let readinessPendingKey = "watch.readiness.pending"
    private static let log = Logger(subsystem: "com.enriquecodes.jarvis.watchkitapp", category: "watch")

    @ObservationIgnored private let link: WatchPhoneLink
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storeURL: URL
    @ObservationIgnored private let outboxURL: URL
    @ObservationIgnored private let sleep: WatchSleepReader
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var saidHello = false
    /// The PushKit token that rode on the hello the phone answered. Until it is the current one,
    /// a tick says hello again instead of only asking for the snapshot.
    @ObservationIgnored private var acknowledgedToken: String?
    @ObservationIgnored private var categories: [String: UNNotificationCategory] = [:]
    /// Recorded notes on disk, until the phone answered for them.
    @ObservationIgnored private let shelf: WatchClipShelf
    /// What a note records with. The smoke puts a stand-in here.
    @ObservationIgnored var makeRecorder: @MainActor () -> any WatchNoteRecording = { WatchRecorder() }
    /// The recorder of the note on screen, while its microphone is open or opening.
    @ObservationIgnored private var recorder: (any WatchNoteRecording)?
    @ObservationIgnored private var recordingTask: Task<Void, Never>?
    /// Closes the note screen, or stops waiting for the phone, after a while.
    @ObservationIgnored private var settlingTask: Task<Void, Never>?
    /// Clips the phone said were sent: its word can come twice (at once, and by the queue).
    @ObservationIgnored private var sentClips: Set<String> = []
    /// The app is showing, which the microphone needs to open.
    @ObservationIgnored private var isInFront = false
    @ObservationIgnored private var isSendingHeldNotes = false
    /// Reads the marked chat on a cadence while its screen shows.
    @ObservationIgnored private var chatLoop: Task<Void, Never>?
    /// What the Smart Stack widget was last told, so an unchanged count costs WidgetKit no reload.
    @ObservationIgnored private var widgetStatus: WatchWidgetStatus?
    /// The last snapshot as the trace told it, so a poll that changed nothing writes no line.
    @ObservationIgnored private var lastSnapshotSummary: String?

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
    /// Recorded notes the system still holds for the iPhone.
    private(set) var clipsWaiting = 0
    /// The chat Home marks: what its card, the widget and Last reply show. Kept across launches,
    /// so a chat opened cold is there before the phone's first snapshot says.
    private(set) var selectedSession: WatchSession?
    var selectedSessionID: String? { selectedSession?.id }
    /// The Watch's PushKit token, once APNs gave one.
    private(set) var pushToken: String?
    var stack: [Screen] = [] {
        // The chat is read only while its screen is the last: a back swipe writes the stack too.
        didSet { if (stack.last == .chat) != (oldValue.last == .chat) { chatShowing(stack.last == .chat) } }
    }
    /// The marked chat as it was last read. Kept across launches, so it opens at once.
    private(set) var chat: WatchChat?
    /// Why the last read of the chat brought nothing, in one line.
    private(set) var chatFailure: String?
    /// What became of a quick reply that did not go as hoped.
    private(set) var chatNotice: String?
    /// The wait for JARVIS's answer to the last thing sent to the marked chat from here.
    private(set) var answerWait: WatchAnswerWait?
    /// The quick reply on its way to the phone.
    private var replyOnItsWay: String?
    let speaker = WatchSpeaker()
    /// "Read answers aloud": what Ask JARVIS brings back is spoken by itself. On by default.
    private(set) var readsAnswersAloud: Bool
    /// The note on the note screen: its clip, and what became of it.
    private(set) var noteFlow = WatchNoteFlow()
    /// One line about what became of the last call or answer that did not go as hoped.
    var notice: String?
    /// "Sleep-aware JARVIS" is on: each morning the Watch reads last night's sleep. Off by
    /// default, and nothing of HealthKit is read while it is.
    private(set) var sleepAware: Bool
    /// Today's word on how the owner slept, read this morning; `unknown` until there is one.
    private(set) var readiness: WatchReadiness
    /// The day `readiness` was read for.
    @ObservationIgnored private var readinessDay: String?
    /// Today's word once read, until the phone says the bridge took it.
    @ObservationIgnored private var pendingReadiness: WatchReadiness?

    init(link: WatchPhoneLink, defaults: UserDefaults, sleep: WatchSleepReader) {
        self.link = link
        self.defaults = defaults
        self.sleep = sleep
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        storeURL = support.appendingPathComponent("watch-requests.json")
        outboxURL = support.appendingPathComponent("watch-outbox.json")
        shelf = WatchClipShelf(directory: support.appendingPathComponent("clips", isDirectory: true))
        store = WatchRequestsStore.load(from: storeURL) ?? WatchRequestsStore()
        outbox = WatchVoiceNoteOutbox.load(from: outboxURL) ?? WatchVoiceNoteOutbox()
        selectedSession = defaults.data(forKey: Self.selectedKey).flatMap { try? JSONDecoder().decode(WatchSession.self, from: $0) }
        pushToken = defaults.string(forKey: Self.tokenKey)
        readsAnswersAloud = defaults.object(forKey: Self.readsAloudKey) as? Bool ?? true
        sleepAware = defaults.bool(forKey: Self.sleepAwareKey)
        readinessDay = defaults.string(forKey: Self.readinessDayKey)
        let isToday = readinessDay == WatchReadiness.dayKey(for: Date())
        let word = defaults.string(forKey: Self.readinessWordKey).flatMap(WatchReadiness.init(rawValue:))
        readiness = isToday ? (word ?? .unknown) : .unknown
        // A word the phone never took is worth saying on the day it was read for only: kept
        // from yesterday, it would be said this morning and taken for today's.
        pendingReadiness = isToday ? defaults.string(forKey: Self.readinessPendingKey).flatMap(WatchReadiness.init(rawValue:)) : nil
        let kept = defaults.data(forKey: Self.chatKey).flatMap { try? JSONDecoder().decode(WatchChat.self, from: $0) }
        chat = kept?.sessionID == selectedSession?.id ? kept : nil
    }

    // MARK: Lifecycle

    /// At launch: the link, the Action button's door, the widget's counts, and the alert
    /// permission for requests.
    func start() {
        let info = Bundle.main.infoDictionary ?? [:]
        WatchTrace.log("launch build \(info["CFBundleVersion"] as? String ?? "?") (\(info["CFBundleShortVersionString"] as? String ?? "?")) "
                       + "watchOS \(WKInterfaceDevice.current().systemVersion), marked chat \(selectedSession == nil ? "none" : "yes"), "
                       + "replies waiting \(outbox.notes.count), clips waiting \(shelf.waiting.count)")
        shelf.clearOld(now: Date())
        link.onActivated = { [weak self] in
            guard let self else { return }
            self.linkReady = true
            WatchTrace.log("link activated=\(Self.yesNo(self.link.isActivated)) reachable=\(Self.yesNo(self.link.isReachable))")
            // What an earlier launch, or a Send before this moment, could not hand over.
            self.handOverClips()
            WatchTrace.flush()
        }
        link.onMessage = { [weak self] message in self?.receive(message) }
        link.onClipTransferred = { [weak self] clip, failure in self?.transferEnded(clip, failure: failure) }
        link.onReachability = { [weak self] reachable in self?.reachabilityChanged(reachable) }
        link.activate()
        WatchTrace.connect { [weak self] lines in self?.link.post(.log(lines)) ?? false }
        #if DEBUG
        // Simulator proof only (`-jarvisSmoke`): seeds the state, and runs a way in before the
        // door is wired, as a cold launch from an intent does. Not in a TestFlight build.
        WatchSmoke.prepare(self)
        #endif
        WatchControlOpener.wire { [weak self] target in self?.open(target.link, from: "intent/control") }
        #if DEBUG
        WatchSmoke.afterLaunch(self)
        #endif
        publishWidgetStatus()
        #if DEBUG
        // A smoke run takes screenshots: the system's permission sheet would cover them.
        let asksPermission = WatchSmoke.steps.isEmpty
        #else
        let asksPermission = true
        #endif
        if asksPermission {
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        }
    }

    static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

    /// Nothing to show: the phone has no sign-in, or JARVIS has no chat and nothing is waiting.
    var hasNoData: Bool { !signedIn || (sessions.isEmpty && store.requests.isEmpty) }

    /// No snapshot yet, and one may still be on its way: the home shows a spinner, not "no data".
    var isWaitingForPhone: Bool { !hasSnapshot && (isReachable || !linkReady) }

    /// The app came to the front: read now, and again on a cadence, while it shows. The marked
    /// chat is read along with it, for Home's card and the widget; its own screen reads faster.
    func becameActive() {
        WatchTrace.log("active")
        isInFront = true
        openKeptEntry()
        // An activation that failed is asked for again, or what waits here would wait for a relaunch.
        if linkReady, !link.isActivated { link.activate() }
        if stack.last == .chat { startChatLoop() }
        guard poll == nil else { return }
        poll = Task { [weak self] in
            await self?.readToday()
            while !Task.isCancelled {
                guard let self else { return }
                await self.greetOrFetch()
                if self.stack.last != .chat { await self.readChat() }
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// A control whose intent the system ran in the widget extension left its place in the App
    /// Group (`WatchControlOpener.arrive`): it opens now, and is looked for once more a moment
    /// later, as shared defaults can reach this process after the app is already in front.
    private func openKeptEntry() {
        if let target = WatchControlOpener.takeKept() {
            open(target.link, from: "control kept by the extension")
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.isInFront, let target = WatchControlOpener.takeKept() else { return }
            self.open(target.link, from: "control kept by the extension")
        }
    }

    /// A note being recorded goes on: the wrist comes down while its owner talks.
    func wentBackground() {
        isInFront = false
        poll?.cancel()
        poll = nil
        chatLoop?.cancel()
        chatLoop = nil
    }

    private func reachabilityChanged(_ reachable: Bool) {
        if reachable != isReachable { WatchTrace.log("reachable=\(Self.yesNo(reachable))") }
        isReachable = reachable
        guard reachable else { return }
        WatchTrace.flush()
        handOverClips()
        Task {
            await greetOrFetch()
            await sendHeldNotes()
            // A chat opened cold waits for this moment to be read.
            if stack.last == .chat { restartChatLoop() }
            await sendReadiness()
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
            WatchTrace.log("hello failed: \(Self.errorKind(error))")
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
            WatchTrace.log("snapshot read failed: \(Self.errorKind(error))")
        }
    }

    /// An error in a few words for the trace: its domain and code, no text from anywhere else.
    static func errorKind(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    // MARK: What the phone sends

    private func receive(_ message: WatchMessage) {
        switch message {
        case .snapshot(let snapshot): apply(snapshot)
        case .voiceNoteResult(let id, let outcome, _): flushed(id: id, outcome: outcome)
        case .answerResult(let requestID, _, let outcome):
            store.settle(requestID, with: outcome)
            persistRequests()
        case .callState(let state): WatchCallCenter.shared.mirror(state)
        case .readinessResult(let sent):
            // The phone is done with the word: it handed it to the bridge, or found it was not
            // its day to hand. One it could not take waits for its next chance.
            if sent {
                pendingReadiness = nil
                saveReadiness()
            }
        case .chat(let chat): take(chat)
        case .clipResult(let result): clipAnswered(result)
        case .hello, .fetch, .voiceNote, .answer, .call, .readiness, .readChat, .log: break
        }
    }

    func apply(_ snapshot: WatchSnapshot) {
        hasSnapshot = true
        signedIn = snapshot.signedIn
        // A signed-in phone that sends no chats at all could not read them (a read that failed
        // leaves the list short): the chats already here stay, rather than Home going empty.
        if !(snapshot.signedIn && snapshot.sessions.isEmpty && !sessions.isEmpty) { sessions = snapshot.sessions }
        // The marked chat stays marked, with the phone's newer title; one that is gone makes
        // room for the first on the list. Not while it is on screen, where a reply tapped would go
        // to a chat the owner is not reading, nor when the phone could not read the list at all,
        // nor while its answer is awaited: a chat just opened may not be on the list yet.
        let awaited = answerWait.map { $0.sessionID == selectedSessionID } ?? false
        let keepsMark = stack.last == .chat || awaited || (signedIn && sessions.isEmpty)
        let marked = sessions.first { $0.id == selectedSessionID } ?? (keepsMark ? selectedSession : sessions.first)
        if marked != selectedSession { select(marked, quietly: true) }
        let summary = "snapshot signedIn=\(Self.yesNo(signedIn)) chats=\(sessions.count) requests=\(snapshot.requests.count) "
            + "marked=\(marked == nil ? "none" : "yes")"
        if summary != lastSnapshotSummary {
            lastSnapshotSummary = summary
            WatchTrace.log(summary)
        }
        let arrivals = store.arrivals(in: snapshot.requests)
        store.apply(snapshot.requests)
        persistRequests()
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

    // MARK: Smart Stack widget

    /// Tells the Smart Stack widget what waits, and JARVIS's last line in the marked chat: they go
    /// into the App Group's defaults it reads, and WidgetKit is asked to reload it on a change.
    private func publishWidgetStatus() {
        let status = WatchWidgetStatus(requests: store.requests.count, notesWaiting: notesWaiting,
                                       chatTitle: selectedSession?.title ?? "", lastLine: chat?.lastLine ?? "")
        guard status != widgetStatus else { return }
        widgetStatus = status
        status.save(to: WatchWidgetStatus.sharedDefaults())
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func persistRequests() {
        store.save(to: storeURL)
        publishWidgetStatus()
    }

    private func persistOutbox() {
        outbox.save(to: outboxURL)
        publishWidgetStatus()
    }

    // MARK: Entry points

    /// Where a tap from outside the app lands: the Smart Stack widget's, the Action button's, a
    /// control's, Siri's or a Shortcut's (`WatchEntry`). None ends in nothing: a note and Ask JARVIS
    /// record for a new chat, a chat that is not there is said on Home, and while a JARVIS call
    /// holds the wrist Home says that nothing opens under it. The tap is not kept for after the call. `source` is for the trace.
    func open(_ target: WatchDeepLink?, from source: String) {
        guard let target else {
            WatchTrace.log("entry \(source): link not understood")
            return
        }
        let onCall = WatchCallCenter.shared.tracked != nil
        let entry = target.entry(hasChat: selectedSession != nil, onCall: onCall)
        WatchTrace.log("entry \(source) \(target) hasChat=\(Self.yesNo(selectedSession != nil)) onCall=\(Self.yesNo(onCall)) -> \(entry)")
        switch entry {
        case .home: stack = []
        case .requests: stack = [.requests]
        case .note: openNote()
        case .ask: openNote(asking: true)
        case .chat: stack = [.chat]
        case .noChatToOpen:
            stack = []
            notice = String(localized: "No chat to open yet — open JARVIS on iPhone.")
        case .heldByCall:
            notice = String(localized: "A JARVIS call is on — try again when it ends.")
            WKInterfaceDevice.current().play(.failure)
        }
    }

    /// Home's mic and Ask JARVIS buttons: a recording for a new chat, also under a call the iPhone
    /// is on.
    func tapMic(asking: Bool = false) {
        WatchTrace.log("entry button=\(asking ? "ask" : "mic") hasChat=\(Self.yesNo(selectedSession != nil)) "
                       + "onCall=\(Self.yesNo(WatchCallCenter.shared.tracked != nil))")
        openNote(asking: asking)
    }

    /// The chat screen's microphone: a recording for that chat.
    func tapReply() {
        WatchTrace.log("entry button=reply hasChat=\(Self.yesNo(selectedSession != nil))")
        guard let session = selectedSession else {
            notice = String(localized: "No chat to open yet — open JARVIS on iPhone.")
            stack = []
            return
        }
        openNote(replyingTo: session)
    }

    // MARK: Voice notes

    /// Marks a chat, and keeps it for the next launch.
    func select(_ session: WatchSession?, quietly: Bool = false) {
        if session?.id != selectedSessionID { forgetChat() }
        selectedSession = session
        publishWidgetStatus()
        if let session, let data = try? JSONEncoder().encode(session) { defaults.set(data, forKey: Self.selectedKey) }
        else { defaults.removeObject(forKey: Self.selectedKey) }
        if !quietly { WKInterfaceDevice.current().play(.click) }
    }

    /// Opens the note screen, which records at once: for a new chat, or for `session` when it is a
    /// reply. `asking` is Ask JARVIS: the new chat then opens here, and its answer is read aloud. A
    /// note still being recorded on the screen stays; one already handed over needs no screen.
    private func openNote(asking: Bool = false, replyingTo session: WatchSession? = nil) {
        guard noteFlow.takesNewNote(screenUp: stack.last == .note) else {
            WatchTrace.log("note screen already recording: nothing new")
            return
        }
        dropUnsentClip()
        settlingTask?.cancel()
        speaker.stop()
        noteFlow = WatchNoteFlow(clip: WatchClip(isAsk: asking, session: session))
        WatchTrace.log("note screen \(Self.short(noteFlow.clip.id)): \(asking ? "ask" : "note") for \(session == nil ? "a new chat" : "its chat")")
        if session == nil { stack = [.note] } else if stack.last != .note { stack.append(.note) }
        startRecording()
    }

    /// An id as the trace and the phone's log tell it.
    private static func short(_ id: String) -> String { String(id.prefix(8)) }

    private func startRecording() {
        let id = noteFlow.clip.id
        let recorder = makeRecorder()
        self.recorder = recorder
        recorder.onEnded = { [weak self] in self?.recordingEnded(id) }
        recordingTask = Task { [weak self] in
            guard let self else { return }
            guard await recorder.requestPermission() else {
                couldNotRecord(id, why: "microphone access is off",
                               saying: String(localized: "The microphone is off for JARVIS. Turn it on in Watch Settings, Privacy & Security, Microphone."))
                return
            }
            // The Action button launches the app: nothing records before it is in front.
            for _ in 0..<50 where !isInFront && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            var why = ""
            for attempt in 1...Self.startTries {
                guard !Task.isCancelled, noteFlow.clip.id == id else { return }
                do {
                    try recorder.start(writingTo: shelf.audioURL(id))
                    noteFlow.started(at: Date())
                    WatchTrace.log("recording started \(Self.short(id)) try=\(attempt)")
                    WKInterfaceDevice.current().play(.start)
                    return
                } catch {
                    why = Self.errorKind(error)
                    if attempt < Self.startTries { try? await Task.sleep(for: .milliseconds(400)) }
                }
            }
            couldNotRecord(id, why: why, saying: String(localized: "Recording could not start."))
        }
    }

    private func couldNotRecord(_ id: String, why: String, saying reason: String) {
        guard !Task.isCancelled, noteFlow.clip.id == id else { return }
        WatchTrace.log("recording could not start \(Self.short(id)): \(why)")
        recorder = nil
        shelf.remove(id)
        noteFlow.couldNotStart(reason)
        WKInterfaceDevice.current().play(.failure)
    }

    /// The recorder stopped by itself: the clip waits on screen for Send.
    private func recordingEnded(_ id: String) {
        guard noteFlow.clip.id == id, recorder != nil else { return }
        WatchTrace.log("recording ended by itself \(Self.short(id))")
        stopRecording()
        if noteFlow.phase != .tooShort { WKInterfaceDevice.current().play(.stop) }
    }

    /// Closes the clip. One that is no note (a slip, or nothing in it) is dropped, and said.
    private func stopRecording() {
        guard let recorder, case .recording = noteFlow.phase else { return }
        self.recorder = nil
        let id = noteFlow.clip.id
        let seconds = recorder.stop()
        let size = try? FileManager.default.attributesOfItem(atPath: shelf.audioURL(id).path)[.size] as? Int
        let bytes = size ?? 0
        WatchTrace.log("recording stopped \(Self.short(id)): \(String(format: "%.1f", seconds)) s, \(bytes) bytes")
        noteFlow.stopped(seconds: seconds, bytes: bytes, nothingRecorded: String(localized: "Nothing was recorded."))
        if case .stopped = noteFlow.phase { return }
        shelf.remove(id)
        WKInterfaceDevice.current().play(.failure)
        if noteFlow.phase == .tooShort {
            WatchTrace.log("too short \(Self.short(id)): dropped")
            closeNoteScreen(after: Self.lineShowsFor)
        }
    }

    /// Send, and Try again: stops the recording, writes the note down and hands the clip to the
    /// system, which delivers it to the iPhone app even when that is not running, and even after
    /// this one closed. Nothing is waited for: with no link yet, or the phone out of reach, the
    /// screen says the note goes later, and closes.
    func sendNote() {
        stopRecording()
        guard noteFlow.send() else { return }
        let clip = noteFlow.clip
        settlingTask?.cancel()
        guard shelf.keep(clip) || handOver(clip, file: shelf.audioURL(clip.id)) else {
            WatchTrace.log("send \(Self.short(clip.id)): could not be written down, nor handed over")
            noteFlow.failed(String(localized: "The note did not reach the iPhone."), mayRetry: true)
            WKInterfaceDevice.current().play(.failure)
            return
        }
        WatchTrace.log("send \(Self.short(clip.id)): kept on the Watch, link=\(Self.yesNo(link.isActivated)) reachable=\(Self.yesNo(isReachable))")
        handOverClips()
        if isReachable { waitForThePhone(clip.id) } else { showQueued(clip.id) }
    }

    /// The note goes when it can: said, and the screen closes.
    private func showQueued(_ id: String) {
        WatchTrace.log("queued line shown \(Self.short(id))")
        noteFlow.queued()
        WKInterfaceDevice.current().play(.notification)
        closeNoteScreen(after: Self.lineShowsFor)
    }

    /// Hands every waiting clip to the system: at Send, when the link activates (so at each
    /// launch), and when the phone comes into reach.
    private func handOverClips() {
        for (clip, isTaken) in shelf.handOver(handOver) {
            WatchTrace.log(isTaken
                ? "transfer queued \(Self.short(clip.id)) \(clip.isAsk ? "ask" : "note") to=\(clip.session == nil ? "new chat" : "its chat")"
                : "transfer waits \(Self.short(clip.id)): the link is not up")
        }
        countWaitingClips()
    }

    private func handOver(_ clip: WatchClip, file: URL) -> Bool {
        #if DEBUG
        if smokeLinkIsUp { return true }
        #endif
        return link.transfer(clip, file: file)
    }

    /// The phone has the clip and is on it. Without a word for a while the screen says so and
    /// closes: the answer, whenever it comes, still counts (`clipAnswered`).
    private func waitForThePhone(_ id: String) {
        settlingTask = Task { [weak self] in
            try? await Task.sleep(for: Self.phonePatience)
            guard !Task.isCancelled, let self, noteFlow.clip.id == id, noteFlow.phase == .sending else { return }
            WatchTrace.log("no answer yet \(Self.short(id)): left to the iPhone")
            noteFlow.unanswered()
            closeNoteScreen(after: Self.lineShowsFor)
        }
    }

    /// The system delivered a clip, or gave up on it: then it waits here again, for the next chance.
    private func transferEnded(_ clip: WatchClip, failure: String?) {
        defer { countWaitingClips() }
        guard let failure else {
            WatchTrace.log("transfer delivered \(Self.short(clip.id))")
            return
        }
        guard !sentClips.contains(clip.id) else { return }
        let isKept = shelf.keep(clip)
        WatchTrace.log("transfer failed \(Self.short(clip.id)): \(failure), \(isKept ? "waits again" : "not kept")")
        if stack.last == .note, noteFlow.clip.id == clip.id, noteFlow.phase == .sending { showQueued(clip.id) }
    }

    /// What the phone did with a clip. A sent Ask opens its new chat here, and its answer is read
    /// aloud; a sent reply is waited for in its chat; a sent note closes, its chat being the
    /// iPhone's to show.
    private func clipAnswered(_ result: WatchClipResult) {
        guard !sentClips.contains(result.id) else { return }
        guard case .sent = result.outcome else {
            guard case .failed(let reason) = result.outcome else { return }
            WatchTrace.log("result \(Self.short(result.id)): not sent, may retry=\(Self.yesNo(result.mayRetry))")
            clipFailed(result.id, reason: reason, mayRetry: result.mayRetry)
            return
        }
        sentClips.insert(result.id)
        shelf.remove(result.id)
        WatchTrace.log("result \(Self.short(result.id)): sent, chat=\(Self.yesNo(result.session != nil)) words=\(Self.wordCount(result.transcript))")
        WKInterfaceDevice.current().play(.success)
        let isOnScreen = stack.last == .note && noteFlow.clip.id == result.id
        if noteFlow.clip.id == result.id { noteFlow.sent() }
        var opensChat = false
        if let session = result.session {
            if result.isAsk, isOnScreen || stack.isEmpty {
                select(session, quietly: true)
                opensChat = true
            }
            // A reply's chat is the marked one; a plain note's new chat is not, and is not waited for.
            waitForAnswer(sent: result.transcript, in: session.id, readsAloud: result.isAsk && readsAnswersAloud)
        }
        if isOnScreen { closeNoteScreen(after: Self.sentShowsFor, openingChat: opensChat) }
        else if opensChat { stack = [.chat] }
        Task { await fetch() }
    }

    /// A clip that did not become a message: its screen says why, with Try again when that is
    /// safe; a screen that is gone leaves it to Home.
    private func clipFailed(_ id: String, reason: String, mayRetry: Bool) {
        // Said already, and Try again may still want the clip.
        if stack.last == .note, noteFlow.clip.id == id, case .failed = noteFlow.phase { return }
        WKInterfaceDevice.current().play(.failure)
        if stack.last == .note, noteFlow.clip.id == id, noteFlow.isWithPhone {
            settlingTask?.cancel()
            noteFlow.failed(reason, mayRetry: mayRetry)
            if !mayRetry { shelf.remove(id) }
        } else {
            shelf.remove(id)
            notice = reason
        }
    }

    /// The note screen closes on its own, onto the chat an Ask opened or whatever was under it.
    private func closeNoteScreen(after delay: Duration, openingChat: Bool = false) {
        settlingTask?.cancel()
        let id = noteFlow.clip.id
        var delay = delay
        #if DEBUG
        if smokeHoldsResults { delay = .seconds(60) }
        #endif
        settlingTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, noteFlow.clip.id == id, stack.last == .note else { return }
            var next = stack
            next.removeLast()
            if openingChat, next.last != .chat { next.append(.chat) }
            stack = next
        }
    }

    /// Cancel and Close: nothing more is sent, and whatever was under the screen is back.
    func closeNote() {
        if noteFlow.isCapturing { WatchTrace.log("note cancelled \(Self.short(noteFlow.clip.id))") }
        settlingTask?.cancel()
        dropUnsentClip()
        if stack.last == .note { stack.removeLast() }
    }

    /// The note screen went. A back swipe is Cancel for a note not sent yet; one already handed
    /// over goes on without it. A JARVIS call that covers the screen ends the recording, and its
    /// clip waits there for Send.
    func noteScreenGone() {
        if stack.last != .note {
            if noteFlow.isCapturing, recorder != nil { WatchTrace.log("note screen left: recording dropped") }
            dropUnsentClip()
        } else if WatchCallCenter.shared.tracked?.adopted == false {
            recordingEnded(noteFlow.clip.id)
        }
    }

    /// Lets go of a clip nothing will send: the microphone closes and the file goes.
    private func dropUnsentClip() {
        recordingTask?.cancel()
        recordingTask = nil
        if let recorder {
            self.recorder = nil
            _ = recorder.stop()
        }
        switch noteFlow.phase {
        case .starting, .recording, .stopped, .blocked, .tooShort, .failed: shelf.remove(noteFlow.clip.id)
        case .sending, .queued, .onItsWay, .sent: break
        }
    }

    /// Everything waiting for the iPhone: recorded notes, and quick replies.
    var notesWaiting: Int { outbox.notes.count + clipsWaiting }

    private func countWaitingClips() {
        clipsWaiting = link.clipsWaiting + shelf.waiting.count
        publishWidgetStatus()
    }

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    // MARK: Text that waited

    /// What the phone said about a quick reply (or a text note an older build kept) that waited. A
    /// refusal keeps it, with the phone's sentence on it, until the owner tries again or drops it.
    private func flushed(id: String, outcome: WatchSendOutcome) {
        guard case .failed(let reason) = outcome else {
            outbox.remove(id: id)
            persistOutbox()
            return
        }
        outbox.refuse(id: id, reason: reason)
        persistOutbox()
        notice = reason
        WKInterfaceDevice.current().play(.failure)
    }

    /// Sends what waits, now, the refused one the owner tapped included.
    func retryHeldNote(_ id: String) {
        outbox.retry(id: id)
        persistOutbox()
        WKInterfaceDevice.current().play(.click)
        guard isReachable else {
            notice = String(localized: "iPhone not in reach — kept, sending when it is.")
            return
        }
        Task { await sendHeldNotes() }
    }

    func dropHeldNote(_ id: String) {
        outbox.remove(id: id)
        persistOutbox()
        WKInterfaceDevice.current().play(.click)
    }

    /// One pass at a time: two would send the same words twice.
    private func sendHeldNotes() async {
        guard !isSendingHeldNotes else { return }
        isSendingHeldNotes = true
        defer { isSendingHeldNotes = false }
        // A note the phone refused waits for the owner; the rest go, oldest first.
        for note in outbox.unsent {
            guard isReachable else { return }
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                let outcome = Self.sentResult(reply)
                WatchTrace.log("held text: \(outcome == .sent ? "sent" : "refused")")
                flushed(id: note.id, outcome: outcome)
                // On its chat's screen, the owner is there for the answer.
                if outcome == .sent, stack.last == .chat, let sessionID = note.session?.id {
                    waitForAnswer(sent: note.transcript, in: sessionID, readsAloud: false)
                }
            } catch {
                // Out of reach again: the rest stay kept.
                return
            }
        }
    }

    /// No word from the phone is no verdict: the text is not shown as sent.
    private static func sentResult(_ reply: WatchMessage?) -> WatchSendOutcome {
        guard case .voiceNoteResult(_, let outcome, _)? = reply else {
            return .failed(String(localized: "The note was not sent."))
        }
        return outcome
    }

    // MARK: The chat

    /// The owner's message while the chat does not hold it yet: on its way, or not saved yet.
    var pendingMessage: String? { replyOnItsWay ?? answerWait?.unsaved(in: chat) }

    var isSendingReply: Bool { replyOnItsWay != nil }

    /// JARVIS is on a turn in the marked chat, whoever asked for it.
    var isJarvisWorking: Bool { answerWait?.phase == .waiting || chat?.isWorking == true }

    /// Opens a chat to read it, which also marks it as the one notes go to; without one, the
    /// marked chat.
    func openChat(_ session: WatchSession? = nil) {
        if let session { select(session) }
        guard selectedSession != nil else {
            notice = String(localized: "No chat to open yet — open JARVIS on iPhone.")
            return
        }
        if stack.last != .chat { stack.append(.chat) }
    }

    /// Another chat is marked: nothing of the last one shows under its title.
    private func forgetChat() {
        speaker.stop()
        chat = nil
        chatFailure = nil
        chatNotice = nil
        answerWait = nil
        defaults.removeObject(forKey: Self.chatKey)
    }

    private func chatShowing(_ isShowing: Bool) {
        chatLoop?.cancel()
        chatLoop = nil
        if isShowing {
            startChatLoop()
        } else {
            speaker.stop()
            chatNotice = nil
        }
    }

    private func restartChatLoop() {
        chatLoop?.cancel()
        chatLoop = nil
        startChatLoop()
    }

    /// Reads the chat now and again while its screen shows: every few seconds while the owner
    /// waits for an answer, else as often as the snapshot. Each read wakes the iPhone app, so
    /// nothing is asked once the screen is gone.
    private func startChatLoop() {
        guard chatLoop == nil else { return }
        chatLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.readChat()
                let isWaiting = self.answerWait?.phase == .waiting
                try? await Task.sleep(for: isWaiting ? WatchAnswerWait.interval : Self.pollInterval)
            }
        }
    }

    /// One read of the marked chat through the phone. A read that brings nothing leaves the
    /// last one on screen, with the reason.
    private func readChat() async {
        // Reachability is not known before the link finished activating.
        await link.whenActivated()
        guard let session = selectedSession else { return }
        guard isReachable else {
            chatNotRead(String(localized: "iPhone not in reach."))
            return
        }
        do {
            let reply: WatchMessage? = try await link.send(.readChat(session))
            guard session.id == selectedSessionID else { return }
            // An iPhone on an older build does not know the question and answers nothing.
            guard case .chat(let chat)? = reply else {
                chatNotRead(String(localized: "The phone did not answer."))
                return
            }
            take(chat)
        } catch {
            guard session.id == selectedSessionID else { return }
            chatNotRead(String(localized: "iPhone not in reach."))
        }
    }

    private func chatNotRead(_ reason: String) {
        if reason != chatFailure { WatchTrace.log("chat read failed: \(reason)") }
        chatFailure = reason
        answerWait?.missed(now: Date())
    }

    /// The phone's reading of the marked chat: shown, kept, and looked at for the answer the
    /// owner waits for. New words are felt on the wrist; the answer to Ask JARVIS is read aloud.
    private func take(_ incoming: WatchChat) {
        guard incoming.sessionID == selectedSessionID else { return }
        if let failure = incoming.failure {
            chatNotRead(failure)
            return
        }
        chatFailure = nil
        if incoming != chat {
            chat = incoming
            if let data = try? JSONEncoder().encode(incoming) { defaults.set(data, forKey: Self.chatKey) }
            publishWidgetStatus()
        }
        guard let news = answerWait?.read(incoming, now: Date()) else { return }
        if news.isNew { WKInterfaceDevice.current().play(.notification) }
        if news.isAnswer, answerWait?.readsAloud == true, stack.last == .chat, isInFront { readAloud(news.message) }
    }

    /// The owner sent something to the marked chat: from here the chat's screen waits for what
    /// JARVIS says to it.
    private func waitForAnswer(sent transcript: String, in sessionID: String, readsAloud: Bool) {
        guard sessionID == selectedSessionID else { return }
        chatNotice = nil
        answerWait = WatchAnswerWait(sent: transcript, sessionID: sessionID, chat: chat, at: Date(),
                                     readsAloud: readsAloud)
        if stack.last == .chat { restartChatLoop() }
    }

    /// Sends one of the chat's one-tap answers. Out of reach it waits with the notes.
    func sendQuickReply(_ words: String) {
        guard let session = selectedSession, replyOnItsWay == nil else { return }
        WKInterfaceDevice.current().play(.click)
        chatNotice = nil
        let note = WatchVoiceNote(transcript: words, session: session, isSpoken: false)
        guard isReachable else {
            keepReply(note)
            return
        }
        replyOnItsWay = words
        Task {
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                replyOnItsWay = nil
                let outcome = Self.sentResult(reply)
                WatchTrace.log("quick reply: \(outcome == .sent ? "sent" : "refused")")
                switch outcome {
                case .sent:
                    WKInterfaceDevice.current().play(.success)
                    waitForAnswer(sent: words, in: session.id, readsAloud: false)
                case .failed(let reason):
                    WKInterfaceDevice.current().play(.failure)
                    chatNotice = reason
                }
            } catch {
                replyOnItsWay = nil
                keepReply(note)
            }
        }
    }

    private func keepReply(_ note: WatchVoiceNote) {
        let isKept = outbox.enqueue(note)
        WatchTrace.log("quick reply: iPhone not in reach, \(isKept ? "kept" : "outbox full")")
        if isKept { persistOutbox() }
        chatNotice = isKept
            ? String(localized: "iPhone not in reach — kept, sending when it is.")
            : String(localized: "iPhone not in reach — too many notes are waiting.")
        WKInterfaceDevice.current().play(isKept ? .notification : .failure)
    }

    /// The speaker button: reads the message, or stops reading it.
    func toggleReading(_ message: WatchChatMessage) {
        if speaker.speakingID == message.id { speaker.stop() } else { readAloud(message) }
    }

    /// Nothing is spoken over a JARVIS call.
    private func readAloud(_ message: WatchChatMessage) {
        guard WatchCallCenter.shared.tracked == nil else { return }
        speaker.speak(message)
    }

    func setReadsAnswersAloud(_ on: Bool) {
        readsAnswersAloud = on
        defaults.set(on, forKey: Self.readsAloudKey)
    }

    // MARK: Sleep

    /// "Sleep-aware JARVIS": nothing is read from HealthKit until this is on, and nothing more
    /// once it is off.
    func setSleepAware(_ on: Bool) {
        guard on != sleepAware else { return }
        sleepAware = on
        defaults.set(on, forKey: Self.sleepAwareKey)
        guard on else {
            // A word not handed over yet is not said after all.
            pendingReadiness = nil
            saveReadiness()
            return
        }
        Task {
            await sleep.requestPermission()
            await readToday()
        }
    }

    /// Today's word on how the owner slept, once the morning's read gave one.
    var todayReadiness: WatchReadiness? { readiness == .unknown ? nil : readiness }

    /// Reads last night once a day: the first time the Watch shows once the night is plausibly
    /// over (`WatchReadiness.nightIsFinished`). A glance at five after four hours asleep does
    /// not spend the day's word on `recover`; unread, the next open after a finished night reads
    /// it. The word is kept until the phone says the bridge took it.
    private func readToday() async {
        let now = Date()
        let day = WatchReadiness.dayKey(for: now)
        // Before four nothing is asked of HealthKit at all: whatever it says, the night is not read.
        guard sleepAware, readinessDay != day, WatchReadiness.isLateEnoughToRead(now) else { return }
        let night = await sleep.lastNight(now: now)
        guard WatchReadiness.nightIsFinished(night, now: now) else { return }
        readinessDay = day
        readiness = WatchReadiness.derive(from: night)
        if readiness != .unknown { pendingReadiness = readiness }
        saveReadiness()
        await sendReadiness()
    }

    /// Says the pending word to the phone, which hands it to the bridge, both with the day it
    /// was read for: on another day it is not today's context, and is dropped here as the phone
    /// and the bridge would drop it there. Out of reach, or not taken, it is said again when the
    /// phone is back.
    private func sendReadiness() async {
        guard let word = pendingReadiness else { return }
        guard let day = readinessDay, day == WatchReadiness.dayKey(for: Date()) else {
            pendingReadiness = nil
            saveReadiness()
            return
        }
        guard isReachable else { return }
        do {
            let reply: WatchMessage? = try await link.send(.readiness(word, day: day))
            if case .readinessResult(true)? = reply {
                pendingReadiness = nil
                saveReadiness()
            }
        } catch {
            // Out of reach after all: said again when it is back.
        }
    }

    private func saveReadiness() {
        defaults.set(readinessDay, forKey: Self.readinessDayKey)
        defaults.set(readiness.rawValue, forKey: Self.readinessWordKey)
        defaults.set(pendingReadiness?.rawValue, forKey: Self.readinessPendingKey)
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
            persistRequests()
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
        persistRequests()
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

    #if DEBUG
    // MARK: The smoke's seams (`WatchSmoke`)

    @ObservationIgnored var smokeHoldsResults = false
    @ObservationIgnored private var smokeLinkIsUp = false

    /// A message as the phone would send it.
    func smokeReceive(_ message: WatchMessage) { receive(message) }

    /// The phone is taken to be in reach, and to have a clip handed over.
    func smokePhoneInReach() {
        smokeLinkIsUp = true
        isReachable = true
    }

    /// The link comes up after a Send it could not take, the phone still out of reach.
    func smokeLinkUp() {
        smokeLinkIsUp = true
        handOverClips()
    }

    /// Two quick replies that wait, one of them refused.
    func smokeHoldReplies() {
        for words in ["Go ahead", "Yes"] {
            _ = outbox.enqueue(WatchVoiceNote(id: words, transcript: words, session: selectedSession, isSpoken: false))
        }
        outbox.refuse(id: "Yes", reason: "JARVIS could not be reached.")
        persistOutbox()
    }
    #endif
}
