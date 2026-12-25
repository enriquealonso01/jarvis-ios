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
    /// How long the note screen says how its send went before it closes on its own.
    static let noteSettlesFor: Duration = .seconds(1)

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
    @ObservationIgnored private var dictation = WatchDictationRequest()
    @ObservationIgnored private var dictationTask: Task<Void, Never>?
    @ObservationIgnored private var settlingTask: Task<Void, Never>?
    /// Reads the marked chat on a cadence while its screen shows.
    @ObservationIgnored private var chatLoop: Task<Void, Never>?
    /// What the Smart Stack widget was last told, so an unchanged count costs WidgetKit no reload.
    @ObservationIgnored private var widgetStatus: WatchWidgetStatus?
    /// The last snapshot as the trace told it, so a poll that changed nothing writes no line.
    @ObservationIgnored private var lastSnapshotSummary: String?
    /// The trace has told the first dictation try without a controller.
    @ObservationIgnored private var toldNoController = false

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
    /// The chat a voice note goes to: the one the home list marks. Kept across launches, so a
    /// note opened cold (the Action button, a widget's tap) knows where it goes before the
    /// phone's first snapshot says.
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
    /// The note on its confirm screen: its words, and what became of a send.
    var noteFlow = WatchNoteFlow()
    /// The number of the latest ask for the note screen (`openNote`). The screen watches it: a
    /// request that comes while it already shows does not make it appear again, so nothing else
    /// tells it to dictate.
    private(set) var noteRequest = 0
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
                       + "notes waiting \(outbox.notes.count)")
        link.onActivated = { [weak self] in
            guard let self else { return }
            self.linkReady = true
            WatchTrace.log("link activated=\(Self.yesNo(self.link.isActivated)) reachable=\(Self.yesNo(self.link.isReachable))")
            WatchTrace.flush()
        }
        link.onMessage = { [weak self] message in self?.receive(message) }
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

    func wentBackground() {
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
        // to a chat the owner is not reading, nor when the phone could not read the list at all.
        let keepsMark = stack.last == .chat || (signedIn && sessions.isEmpty)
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
        let status = WatchWidgetStatus(requests: store.requests.count, notesWaiting: outbox.notes.count,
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
    /// control's, Siri's or a Shortcut's (`WatchEntry`). None ends in nothing: with no chat marked
    /// the note screen still opens (the phone picks its newest chat), a chat that is not there
    /// is said on Home, and while a JARVIS call holds the wrist Home says that nothing opens
    /// under it. The tap is not kept for after the call. `source` is for the trace.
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

    /// Home's mic and Ask JARVIS buttons. They open the note screen with or without a marked
    /// chat, and under a call the iPhone is on, as they always did.
    func tapMic(asking: Bool = false) {
        WatchTrace.log("entry button=\(asking ? "ask" : "mic") hasChat=\(Self.yesNo(selectedSession != nil)) "
                       + "onCall=\(Self.yesNo(WatchCallCenter.shared.tracked != nil))")
        openNote(asking: asking)
    }

    // MARK: Voice notes

    /// Marks the chat a note goes to, and keeps it for the next launch.
    func select(_ session: WatchSession?, quietly: Bool = false) {
        if session?.id != selectedSessionID { forgetChat() }
        selectedSession = session
        publishWidgetStatus()
        if let session, let data = try? JSONEncoder().encode(session) { defaults.set(data, forKey: Self.selectedKey) }
        else { defaults.removeObject(forKey: Self.selectedKey) }
        if !quietly { WKInterfaceDevice.current().play(.click) }
    }

    /// Opens the note screen for a tap that asks for one: the mic button, the Action button, a
    /// widget's tap. `WatchNoteRequest` says what the tap does with the note already on the flow,
    /// which depends on whether the screen is the one showing. `asking` is Ask JARVIS: the words go
    /// as soon as they are spoken. With no chat marked the screen opens all the same: the note
    /// names none, and the phone sends it to its most recently used chat.
    func openNote(asking: Bool = false) {
        switch WatchNoteRequest.resolve(note: noteFlow, screenUp: stack.last == .note, dictation: &dictation) {
        case .nothing:
            WatchTrace.log("note screen already busy: nothing new")
        case .showAgain:
            WatchTrace.log("note screen shown again")
            pushNoteScreen()
        case .dictate(let ask):
            WatchTrace.log("note screen: \(asking ? "ask" : "note") #\(ask)")
            speaker.stop()
            WKInterfaceDevice.current().play(.start)
            noteFlow = WatchNoteFlow()
            noteFlow.isAsk = asking
            noteRequest = ask
            toldNoController = false
            pushNoteScreen()
        }
    }

    /// Takes a waiting note back into the note screen, where it can be changed, sent again or
    /// dropped. Nothing is dictated over it.
    func editHeldNote(_ id: String) {
        guard let taken = outbox.take(id: id) else { return }
        persistOutbox()
        WKInterfaceDevice.current().play(.click)
        noteFlow.takeBack(taken.note.transcript, refusal: taken.refusal)
        pushNoteScreen()
    }

    private func pushNoteScreen() {
        settlingTask?.cancel()
        settlingTask = nil
        stack.removeAll { $0 == .note }
        stack.append(.note)
    }

    /// The note screen is up, or was asked for again while up: its dictation is presented now,
    /// or as soon as there is an interface controller to present from. A cold launch (the
    /// Action button, a widget's tap) has none for a moment, so the try is repeated on later
    /// turns of the main run loop, and the screen asks again whenever it appears. The tap is
    /// never dropped.
    func noteScreenAppeared() {
        guard dictation.isPending else { return }
        #if DEBUG
        // A smoke run that wants to see the note screen itself, not the system input over it.
        if WatchSmoke.steps.contains("nodictate") {
            WatchTrace.log("smoke: automatic dictation skipped")
            return
        }
        #endif
        dictate()
    }

    private func dictate() {
        dictationTask?.cancel()
        dictationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.dictationTry() else { return }
            }
        }
    }

    /// One try at presenting the dictation. True to try again: there was no interface controller
    /// yet, and the tries are not spent.
    private func dictationTry() async -> Bool {
        let controller = WKApplication.shared().visibleInterfaceController
        if controller == nil, !toldNoController {
            toldNoController = true
            WatchTrace.log("dictation: visibleInterfaceController nil, trying again")
        }
        guard dictation.takeTurn(hasController: controller != nil) else {
            guard dictation.shouldKeepTrying else {
                if dictation.isPending { WatchTrace.log("dictation: no controller after \(dictation.turns) tries, Speak button only") }
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
            return true
        }
        WatchTrace.log("dictation: controller found, presented")
        // No suggestions: the controller opens on the microphone, not on a list to pick from.
        controller?.presentTextInputController(withSuggestions: nil, allowedInputMode: .plain) { [weak self] results in
            Task { @MainActor in self?.dictated(results?.first as? String) }
        }
        return false
    }

    /// The system dictation's words. Nothing dictated, or its own cancel, closes the screen with
    /// no draft. Ask JARVIS sends them at once.
    private func dictated(_ words: String?) {
        dictation.answered()
        guard noteFlow.dictated(words) else {
            WatchTrace.log("dictation cancelled")
            closeNote()
            return
        }
        WatchTrace.log("dictation gave \(Self.wordCount(noteFlow.draft)) words")
        if noteFlow.isAsk { sendNote() }
    }

    /// The note screen's Speak button (`TextFieldLink`): the system's own input, dictation first,
    /// which needs no WatchKit controller. Its cancel leaves the screen as it was. Ask JARVIS
    /// sends the words at once, as after the automatic dictation.
    func spoke(_ words: String) {
        guard noteFlow.phase == .editing else { return }
        guard noteFlow.dictated(words) else {
            WatchTrace.log("speak button gave nothing")
            return
        }
        WatchTrace.log("speak button gave \(Self.wordCount(noteFlow.draft)) words")
        if noteFlow.isAsk { sendNote() }
    }

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// Sends the note through the phone. A phone out of reach keeps it; otherwise the screen
    /// stays until the phone said the server took it.
    func sendNote() {
        guard noteFlow.send() else { return }
        // No chat marked: the note names none, and the phone picks its most recently used.
        let note = WatchVoiceNote(transcript: noteFlow.trimmed, session: selectedSession)
        let isAsk = noteFlow.isAsk
        WatchTrace.log("send \(isAsk ? "ask" : "note") words=\(Self.wordCount(note.transcript)) "
                       + "to=\(note.session == nil ? "newest" : "marked") reachable=\(Self.yesNo(isReachable))")
        guard isReachable else {
            keep(note)
            return
        }
        Task {
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                let (outcome, chosen) = Self.sentResult(reply)
                settled(note, isAsk: isAsk, with: outcome, chosen: chosen)
            } catch {
                WatchTrace.log("send failed: \(Self.errorKind(error)), keeping it")
                keep(note)
            }
        }
    }

    /// Cancel on the note screen: the draft is dropped and the list is back.
    func cancelNote() { closeNote() }

    /// What the phone said about the note on its confirm screen. One that went opens its chat,
    /// where the answer will show.
    /// `chosen` is the chat the phone picked for a note that named none: it becomes the marked
    /// chat when none is, so the answer shows where the owner will look.
    private func settled(_ note: WatchVoiceNote, isAsk: Bool, with outcome: WatchSendOutcome, chosen: WatchSession?) {
        switch outcome {
        case .sent:
            WatchTrace.log("send: sent\(chosen == nil ? "" : " to the phone's newest chat")")
            if selectedSession == nil, let chosen { select(chosen, quietly: true) }
            let sessionID = note.session?.id ?? chosen?.id
            noteFlow.sent()
            WKInterfaceDevice.current().play(.success)
            if let sessionID { waitForAnswer(sent: note.transcript, in: sessionID, readsAloud: isAsk && readsAnswersAloud) }
            settleThenClose(showingChat: sessionID != nil && sessionID == selectedSessionID)
        case .failed(let reason):
            WatchTrace.log("send: refused by the phone")
            // The words stay, with the phone's reason, to be changed and sent again.
            noteFlow.refused(reason)
            WKInterfaceDevice.current().play(.failure)
            // A screen swiped away kept this flow for the answer to land on; with nothing showing
            // the refusal, home says it, as it does for a refused note from the outbox.
            if stack.last != .note { notice = reason }
        }
    }

    /// How the send went stays on screen a moment, then the screen closes on its own, onto the
    /// chat it went to or whatever was under it.
    private func settleThenClose(showingChat: Bool = false) {
        dictationTask?.cancel()
        settlingTask = Task { [weak self] in
            try? await Task.sleep(for: Self.noteSettlesFor)
            guard !Task.isCancelled, let self else { return }
            let isUp = self.stack.last == .note
            self.closeNote()
            if showingChat, isUp, self.stack.last != .chat { self.stack.append(.chat) }
        }
    }

    private func closeNote() {
        dictationTask?.cancel()
        settlingTask?.cancel()
        dictation = WatchDictationRequest()
        if stack.last == .note { stack.removeLast() }
        noteFlow = WatchNoteFlow()
    }

    /// The note screen is no longer the stack's last, which a back swipe does without `closeNote`:
    /// a note with the phone keeps its flow, for the phone's answer to land on and for the next
    /// ask to show it again (`WatchNoteRequest.showAgain`); anything else closes as Cancel closes
    /// it. A call covering the stack is not this: the screen is still the stack's last, and is
    /// back when the call ends.
    func noteScreenGone() {
        guard stack.last != .note else { return }
        guard noteFlow.phase == .sending else {
            closeNote()
            return
        }
        // Kept for its answer. Nothing of dictation is kept with it.
        dictationTask?.cancel()
        dictation = WatchDictationRequest()
    }

    /// The phone is out of reach: the note waits here, and leaves when the phone is back.
    private func keep(_ note: WatchVoiceNote) {
        guard outbox.enqueue(note) else {
            WatchTrace.log("send: iPhone not in reach and the outbox is full")
            // A full outbox refuses the note, which stays on screen with that said.
            noteFlow.refused(String(localized: "iPhone not in reach — too many notes are waiting."))
            WKInterfaceDevice.current().play(.failure)
            return
        }
        persistOutbox()
        WatchTrace.log("send: iPhone not in reach, kept (\(outbox.notes.count) waiting)")
        noteFlow.kept()
        WKInterfaceDevice.current().play(.notification)
        settleThenClose()
    }

    /// What the phone said about a note the Watch wrote down. A refusal keeps the note where it
    /// waited, with the phone's sentence on it, until the owner takes it back or drops it.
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

    private func sendHeldNotes() async {
        // A note the phone refused waits for the owner; the rest go, oldest first.
        for note in outbox.unsent {
            guard isReachable else { return }
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                let (outcome, chosen) = Self.sentResult(reply)
                WatchTrace.log("held note: \(outcome == .sent ? "sent" : "refused")")
                flushed(id: note.id, outcome: outcome)
                // On its chat's screen, the owner is there for the answer.
                if outcome == .sent, stack.last == .chat, let sessionID = note.session?.id ?? chosen?.id {
                    waitForAnswer(sent: note.transcript, in: sessionID, readsAloud: false)
                }
            } catch {
                // Out of reach again: the rest stay kept.
                return
            }
        }
    }

    /// No word from the phone is no verdict: the note is not shown as sent. With it, the chat
    /// the phone chose for a note that named none.
    private static func sentResult(_ reply: WatchMessage?) -> (WatchSendOutcome, WatchSession?) {
        guard case .voiceNoteResult(_, let outcome, let chosen)? = reply else {
            return (.failed(String(localized: "The note was not sent.")), nil)
        }
        return (outcome, chosen)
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
        if news.isAnswer, answerWait?.readsAloud == true, stack.last == .chat { readAloud(news.message) }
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
                let (outcome, _) = Self.sentResult(reply)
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
    #if DEBUG
    /// The smoke's seam: a chat as the phone would answer it.
    func smokeTake(_ chat: WatchChat) { take(chat) }
    #endif

    func pushTokenUpdated(_ token: String) {
        pushToken = token
        defaults.set(token, forKey: Self.tokenKey)
        guard saidHello, isReachable else { return }
        Task { await hello() }
    }
}
