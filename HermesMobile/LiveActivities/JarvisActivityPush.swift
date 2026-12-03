import Foundation

/// What the Live Activity manager needs of whoever delivers an activity's pushes: Hermex's
/// relay (`PushActivityRegistrar`) for a paired server, or the JARVIS push bridge
/// (`JarvisActivityPush`) for the JARVIS host. `owner` is the ActivityKit activity's id.
@MainActor protocol ActivityPushRegistering: AnyObject {
    /// The route for `owner` is confirmed under the token and session it last asked for.
    func isRegistered(_ owner: String) -> Bool
    func register(owner: String, server: URL, sessionID: String, token: String) async
    /// Waits for `owner`'s registration to settle: true once confirmed, false when it fails,
    /// is retired, or does not settle within `limit`.
    func awaitRegistration(_ owner: String, limit: Duration) async -> Bool
    func retire(owner: String, server: URL?, sessionID: String?) async
}

extension PushActivityRegistrar: ActivityPushRegistering {}

/// Hands a Live Activity's push token to the JARVIS push bridge (`POST /bridge/activities/register`),
/// which watches that session on the host and pushes its state to the Lock Screen and Dynamic
/// Island while the app is suspended: still working, waiting for the user, finished. Without
/// it an activity froze on its last frame the moment the app left the foreground, since
/// nothing else can write to it then.
///
/// One route per activity, keyed by its ActivityKit id. Calls run one at a time, so a retire
/// queued behind a register lands after it. A failed register leaves the activity
/// unregistered, and the manager then marks it stale as before.
@MainActor final class JarvisActivityPush: ActivityPushRegistering {
    static let shared = JarvisActivityPush()

    /// Only the JARVIS host has the bridge, and it can only watch that host's sessions.
    static func covers(_ server: URL) -> Bool {
        JarvisBotRouting.asksTheBox(at: server)
    }

    /// Posts `body` to the bridge path and answers the HTTP status; throws on a transport or
    /// sign-in failure.
    typealias Send = @MainActor (_ path: String, _ body: [String: Any]) async throws -> Int

    struct Registration: Equatable {
        let sessionID: String
        let token: String
    }

    private let send: Send
    /// What each activity wants registered, and what the bridge confirmed.
    private var desired: [String: Registration] = [:]
    private var confirmed: [String: Registration] = [:]
    private var waiters: [String: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    private var tail: Task<Void, Never>?

    /// `send` stands in for the bridge in tests; nil posts with the app's Bearer.
    init(send: Send? = nil) {
        if let send {
            self.send = send
        } else {
            self.send = { path, body in
                try await JarvisCallEndpoints.bridgeExchange(path, method: "POST", body: body).status
            }
        }
    }

    func isRegistered(_ owner: String) -> Bool {
        guard let wanted = desired[owner] else { return false }
        return confirmed[owner] == wanted
    }

    func register(owner: String, server: URL, sessionID: String, token: String) async {
        let wanted = Registration(sessionID: sessionID, token: token)
        desired[owner] = wanted
        await enqueue { [weak self] in await self?.put(owner) }
        // A rotated token queued its own call, and that one settles the waiters.
        guard desired[owner] == wanted else { return }
        resolve(owner, registered: isRegistered(owner))
    }

    func awaitRegistration(_ owner: String, limit: Duration) async -> Bool {
        if isRegistered(owner) { return true }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.resolve(owner, registered: false)
        }
        defer { timeout.cancel() }
        if desired[owner] != nil {
            // The token is in hand, so its call is queued, finished or failed: once the queue
            // drains, what the bridge answered is the answer.
            let pending = tail
            Task { [weak self] in
                await pending?.value
                guard let self else { return }
                self.resolve(owner, registered: self.isRegistered(owner))
            }
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                waiters[owner, default: [:]][id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters[owner]?.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    func retire(owner: String, server: URL?, sessionID: String?) async {
        let wasKnown = desired.removeValue(forKey: owner) != nil
        let wasConfirmed = confirmed.removeValue(forKey: owner) != nil
        resolve(owner, registered: false)
        // An activity a previous launch registered is unknown here; the bridge still has it.
        guard wasKnown || wasConfirmed || sessionID != nil else { return }
        await enqueue { [weak self] in await self?.delete(owner) }
    }

    private func put(_ owner: String) async {
        guard let wanted = desired[owner], confirmed[owner] != wanted else { return }
        do {
            let status = try await send("activities/register",
                                        ["owner": owner, "session_id": wanted.sessionID, "token": wanted.token])
            guard (200...299).contains(status) else {
                JarvisClientLog.record("liveActivity", "the bridge refused an activity (HTTP \(status))",
                                       path: "/bridge/activities/register")
                return
            }
            if desired[owner] == wanted { confirmed[owner] = wanted }
        } catch {
            JarvisClientLog.record("liveActivity", "activity registration failed (\(type(of: error)))",
                                   path: "/bridge/activities/register")
        }
    }

    private func delete(_ owner: String) async {
        // The owner may have registered again while this waited in line.
        guard desired[owner] == nil else { return }
        _ = try? await send("activities/retire", ["owner": owner])
    }

    private func resolve(_ owner: String, registered: Bool) {
        for waiter in (waiters.removeValue(forKey: owner) ?? [:]).values { waiter.resume(returning: registered) }
    }

    /// Runs `work` after every call queued before it.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let task = Task {
            await previous?.value
            await work()
        }
        tail = task
        await task.value
    }
}

/// What one `session.active_list` reply says of each stored session's run, and what a Live
/// Activity no chat is feeding does about it. The Sessions list reads that reply whenever it is
/// on screen, and the app reads it once each time it comes to the foreground, so an activity
/// whose chat is closed ends or catches up with the host instead of holding its last frame.
enum HermesRunSettlement {
    enum State: Equatable { case running, waiting }

    enum Action: Equatable {
        case keep
        /// The host no longer runs the session: the activity ends as complete.
        case end
        /// The host still runs it, and the activity shows otherwise: write this state.
        case show(AgentRunActivityAttributes.ContentState)
    }

    /// How long after its start an activity is left alone when the host lists no run for it:
    /// the prompt may not have reached the host yet.
    static let startGrace: TimeInterval = 6

    /// Each listed session's state by stored key. `waiting` wins over a running status and
    /// `idle` is no run; a status this build doesn't know counts as running, so an unfamiliar
    /// one never ends an activity.
    static func states(_ items: [BotJSON]) -> [String: State] {
        var states: [String: State] = [:]
        for item in items {
            guard let key = item["session_key"].text, !key.isEmpty,
                  let status = item["status"].text, status != "idle" else { continue }
            if status == "waiting" {
                states[key] = .waiting
            } else if states[key] == nil {
                states[key] = .running
            }
        }
        return states
    }

    /// What an unfed activity showing `shown` does, given the keys its session may run under.
    /// `isPushDriven` is true while the bridge's pushes write its state: then only its end is
    /// decided here, so two writers never take turns on what it shows.
    static func action(keys: Set<String>, states: [String: State],
                       shown: AgentRunActivityAttributes.ContentState, startedAt: Date,
                       isPushDriven: Bool, now: Date) -> Action {
        // With no key to look for, the read cannot show the run is over.
        guard !keys.isEmpty else { return .keep }
        let found = keys.compactMap { states[$0] }
        guard let state = found.contains(.waiting) ? State.waiting : found.first else {
            return now.timeIntervalSince(startedAt) < startGrace ? .keep : .end
        }
        guard !isPushDriven else { return .keep }
        var fresh = shown
        fresh.isStale = false
        switch state {
        case .waiting:
            let asksUser: Set<AgentRunActivityStatus> = [.waiting, .waitingForApproval, .waitingForClarification]
            if !asksUser.contains(shown.status) {
                fresh.status = .waiting
                fresh.tool = nil
                fresh.currentActivity = AgentRunActivityStatus.waiting.title
            }
        case .running:
            // Without the chat's stream the tool in hand is unknown, so the status says only
            // that the run goes on.
            if shown.isStale || shown.status != .thinking {
                fresh.status = .thinking
                fresh.tool = nil
                fresh.currentActivity = String(localized: "Working")
            }
        }
        guard fresh != shown else { return .keep }
        fresh.updatedAt = now
        return .show(fresh)
    }
}
