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
    /// What the Smart Stack widget was last told, so an unchanged count costs WidgetKit no reload.
    @ObservationIgnored private var widgetStatus: WatchWidgetStatus?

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
    var stack: [Screen] = []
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
        sleepAware = defaults.bool(forKey: Self.sleepAwareKey)
        readinessDay = defaults.string(forKey: Self.readinessDayKey)
        let isToday = readinessDay == WatchReadiness.dayKey(for: Date())
        let word = defaults.string(forKey: Self.readinessWordKey).flatMap(WatchReadiness.init(rawValue:))
        readiness = isToday ? (word ?? .unknown) : .unknown
        // A word the phone never took is worth saying on the day it was read for only: kept
        // from yesterday, it would be said this morning and taken for today's.
        pendingReadiness = isToday ? defaults.string(forKey: Self.readinessPendingKey).flatMap(WatchReadiness.init(rawValue:)) : nil
    }

    // MARK: Lifecycle

    /// At launch: the link, the Action button's door, the widget's counts, and the alert
    /// permission for requests.
    func start() {
        link.onActivated = { [weak self] in self?.linkReady = true }
        link.onMessage = { [weak self] message in self?.receive(message) }
        link.onReachability = { [weak self] reachable in self?.reachabilityChanged(reachable) }
        link.activate()
        WatchControlOpener.wire { [weak self] in self?.controlTapped() }
        publishWidgetStatus()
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
            await self?.readToday()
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
            persistRequests()
        case .callState(let state): WatchCallCenter.shared.mirror(state)
        case .readinessResult(let sent):
            // The phone is done with the word: it handed it to the bridge, or found it was not
            // its day to hand. One it could not take waits for its next chance.
            if sent {
                pendingReadiness = nil
                saveReadiness()
            }
        case .hello, .fetch, .voiceNote, .answer, .call, .readiness: break
        }
    }

    func apply(_ snapshot: WatchSnapshot) {
        hasSnapshot = true
        signedIn = snapshot.signedIn
        sessions = snapshot.sessions
        // The marked chat stays marked, with the phone's newer title; one that is gone makes
        // room for the first on the list.
        let marked = sessions.first { $0.id == selectedSessionID } ?? sessions.first
        if marked != selectedSession { select(marked, quietly: true) }
        // A poll snapshot that arrived while a note was being written can leave no chat marked:
        // Send follows it, instead of staying live with nowhere for the note to go.
        noteFlow.hasChat = marked != nil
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

    /// Tells the Smart Stack widget what waits: the counts go into the App Group's defaults it
    /// reads, and WidgetKit is asked to reload it when they changed.
    private func publishWidgetStatus() {
        let status = WatchWidgetStatus(requests: store.requests.count, notesWaiting: outbox.notes.count)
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

    /// The Action button's control: straight into a note, unless a call holds the wrist.
    func controlTapped() {
        switch WatchControlAction.forTap(onCall: WatchCallCenter.shared.tracked != nil) {
        case .nothing: break
        case .dictate: openNote()
        }
    }

    /// Where the Smart Stack widget's tap lands: the requests when some wait, else the quick
    /// note, on the microphone. With no chat marked a note has nowhere to go, so the tap lands
    /// on home, where one is picked. A JARVIS call holds the wrist, as it does for the Action
    /// button: nothing opens under it, and the tap is not kept for after it.
    func open(_ target: WatchDeepLink?) {
        guard let target = target?.opening(onCall: WatchCallCenter.shared.tracked != nil) else { return }
        switch target {
        case .requests: stack = [.requests]
        case .note:
            if !openNote() { stack = [] }
        case .home: stack = []
        }
    }

    // MARK: Voice notes

    /// Marks the chat a note goes to, and keeps it for the next launch.
    func select(_ session: WatchSession?, quietly: Bool = false) {
        selectedSession = session
        if let session, let data = try? JSONEncoder().encode(session) { defaults.set(data, forKey: Self.selectedKey) }
        else { defaults.removeObject(forKey: Self.selectedKey) }
        if !quietly { WKInterfaceDevice.current().play(.click) }
    }

    /// Opens the note screen for a tap that asks for one: the mic button, the Action button, a
    /// widget's tap. `WatchNoteRequest` says what the tap does with the note already on the flow,
    /// which depends on whether the screen is the one showing. False, and nothing opens, when no
    /// chat is marked.
    @discardableResult
    func openNote() -> Bool {
        switch WatchNoteRequest.resolve(hasChat: selectedSession != nil, note: noteFlow,
                                        screenUp: stack.last == .note, dictation: &dictation) {
        case .nowhere:
            return false
        case .nothing:
            return true
        case .showAgain:
            pushNoteScreen()
            return true
        case .dictate(let ask):
            WKInterfaceDevice.current().play(.start)
            noteFlow = WatchNoteFlow()
            noteRequest = ask
            pushNoteScreen()
            return true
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
        guard dictation.takeTurn(hasController: controller != nil) else {
            guard dictation.shouldKeepTrying else { return false }
            try? await Task.sleep(for: .milliseconds(50))
            return true
        }
        // No suggestions: the controller opens on the microphone, not on a list to pick from.
        controller?.presentTextInputController(withSuggestions: nil, allowedInputMode: .plain) { [weak self] results in
            Task { @MainActor in self?.dictated(results?.first as? String) }
        }
        return false
    }

    /// The system dictation's words. Nothing dictated, or its own cancel, closes the screen with
    /// no draft.
    private func dictated(_ words: String?) {
        dictation.answered()
        if !noteFlow.dictated(words) { closeNote() }
    }

    /// Sends the note through the phone. A phone out of reach keeps it; otherwise the screen
    /// stays until the phone said the server took it.
    func sendNote() {
        guard let session = selectedSession, noteFlow.send() else { return }
        let note = WatchVoiceNote(transcript: noteFlow.trimmed, session: session)
        guard isReachable else {
            keep(note)
            return
        }
        Task {
            do {
                let reply: WatchMessage? = try await link.send(.voiceNote(note))
                settled(with: Self.sentOutcome(reply))
            } catch {
                keep(note)
            }
        }
    }

    /// Cancel on the note screen: the draft is dropped and the list is back.
    func cancelNote() { closeNote() }

    /// What the phone said about the note on its confirm screen.
    private func settled(with outcome: WatchSendOutcome) {
        switch outcome {
        case .sent:
            noteFlow.sent()
            WKInterfaceDevice.current().play(.success)
            settleThenClose()
        case .failed(let reason):
            // The words stay, with the phone's reason, to be changed and sent again.
            noteFlow.refused(reason)
            WKInterfaceDevice.current().play(.failure)
            // A screen swiped away kept this flow for the answer to land on; with nothing showing
            // the refusal, home says it, as it does for a refused note from the outbox.
            if stack.last != .note { notice = reason }
        }
    }

    /// How the send went stays on screen a moment, then the screen closes on its own.
    private func settleThenClose() {
        dictationTask?.cancel()
        settlingTask = Task { [weak self] in
            try? await Task.sleep(for: Self.noteSettlesFor)
            guard !Task.isCancelled else { return }
            self?.closeNote()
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
            // A full outbox refuses the note, which stays on screen with that said.
            noteFlow.refused(String(localized: "iPhone not in reach — too many notes are waiting."))
            WKInterfaceDevice.current().play(.failure)
            return
        }
        persistOutbox()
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
}
