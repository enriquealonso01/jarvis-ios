import Foundation

/// JARVIS's specialists are Bots: one Hermes Profile per domain (iOS Builder first), each
/// knowing only its own. A new chat on the general Profile asks the box which Bot its first
/// message belongs to and, when one claims it, opens the chat in that Bot before the message
/// goes out (`docs/agents/bots.md` § Bot routing). Nothing else moves: a chat opened in a Bot,
/// or in a Profile the user picked, stays where it is.
struct JarvisBotRoute: Decodable, Equatable, Sendable {
    /// The Profile that should own the message, or `general`.
    let profile: String
    let confidence: Double
    let reason: String?
    /// The Bot's title ("iOS Builder"); nil for general.
    let title: String?
}

enum JarvisBotRouting {
    /// The box's general Profile, the only one whose new chats are routed.
    static let generalProfile = "default"
    /// A guess below this keeps the chat general.
    static let minimumConfidence = 0.7
    /// The first message waits at most this long for the box, then goes out as general. The
    /// box's own limit is four seconds.
    static let timeout: Duration = .milliseconds(4500)

    static func routes(profile: String) -> Bool { profile == generalProfile }

    /// The push bridge that answers `/bridge/route` is the JARVIS host. A Debug build pointed
    /// at `scripts/local-hermes` (the Maestro runner) has no bridge, and waiting on it only
    /// delays the first message. Release builds always use the production address.
    static func asksTheBox(at url: URL) -> Bool {
        url.host?.caseInsensitiveCompare(JarvisServer.productionAddress.host ?? "") == .orderedSame
    }

    /// The Bot `reply` moves the chat to, or nil: no reply, a general or low-confidence one, or
    /// the Profile the chat is already on.
    static func destination(_ reply: JarvisBotRoute?, current: String) -> String? {
        guard let reply else { return nil }
        let profile = reply.profile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.isEmpty, profile != "general", profile != current,
              reply.confidence >= minimumConfidence else { return nil }
        return profile
    }

    /// The notice the moved chat opens with: the Bot's title, else its Profile name.
    static func notice(for reply: JarvisBotRoute, profile: String) -> String {
        let title = reply.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String(localized: "Opened in \(title.isEmpty ? profile : title)")
    }
}

/// What the box answers to a tapped "Continue with <specialist>" button.
enum JarvisContinuation: Equatable, Sendable {
    /// Open a new chat in `profile` and send `seed` as its first message.
    case open(profile: String, title: String, seed: String)
    /// The box has no such route, has it switched off, or knows no such specialist.
    case unavailable
    /// No usable answer: the network, or the box failing.
    case failed
}

/// The JARVIS push bridge's `/bridge/route`, `/bridge/route/undo` and `/bridge/continue`, signed
/// with the app's native Bearer (`JarvisVoiceAuth`). For a route any failure, the timeout
/// included, is no route: the chat stays general.
@MainActor
enum JarvisBotRouter {
    /// Tests stand in for `/bridge/route` here; nil (the default) asks the box.
    nonisolated(unsafe) static var testHook: (@MainActor (String, String) async -> JarvisBotRoute?)?
    /// Tests answer any of the three here, path and JSON body to status and reply.
    nonisolated(unsafe) static var testBridge: (@MainActor (String, Data) async throws -> (Int, Data))?

    /// `chatID` names the new chat to the box, which keeps one decision for it and can undo it.
    static func route(_ text: String, current: String, chatID: String = UUID().uuidString.lowercased(),
                      hasAttachments: Bool = false) async -> JarvisBotRoute? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let testHook { return await testHook(trimmed, current) }
        guard reachesTheBox else { return nil }
        do {
            let body = try JSONSerialization.data(withJSONObject: [
                "text": trimmed, "profile": current, "chat_id": chatID, "attachments": hasAttachments
            ] as [String: Any])
            let (status, data) = try await withTimeout(JarvisBotRouting.timeout) { try await post("route", body) }
            guard (200...299).contains(status) else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(JarvisBotRoute.self, from: data)
        } catch {
            JarvisClientLog.record("route", "no route (\(type(of: error))); the chat stays on \(current)", path: "/bridge/route")
            return nil
        }
    }

    /// Tells the box its move of the chat it knows as `chatID` was wrong. The chat moves back
    /// whatever it says, so a failure is only logged.
    static func undo(chatID: String) async {
        guard reachesTheBox else { return }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["chat_id": chatID])
            let (status, _) = try await withTimeout(.seconds(10)) { try await post("route/undo", body) }
            guard (200...299).contains(status) else { throw URLError(.badServerResponse) }
        } catch {
            JarvisClientLog.record("route", "undo not recorded (\(type(of: error)))", path: "/bridge/route/undo")
        }
    }

    private struct ContinueReply: Decodable {
        let profile: String
        let title: String?
        let seedMessage: String
        enum CodingKeys: String, CodingKey { case profile, title, seedMessage = "seed_message" }
    }

    /// Hands the chat stored as `chatID` over to `role`, with `brief` as what it needs to know.
    static func continueIn(role: String, brief: String, chatID: String) async -> JarvisContinuation {
        guard reachesTheBox else { return .unavailable }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["chat_id": chatID, "to_role": role, "brief": brief])
            let (status, data) = try await withTimeout(.seconds(10)) { try await post("continue", body) }
            if [404, 422, 503].contains(status) { return .unavailable }
            guard (200...299).contains(status) else { throw URLError(.badServerResponse) }
            let reply = try JSONDecoder().decode(ContinueReply.self, from: data)
            guard !reply.profile.isEmpty, !reply.seedMessage.isEmpty else { throw URLError(.cannotParseResponse) }
            let title = reply.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .open(profile: reply.profile, title: title.isEmpty ? reply.profile : title, seed: reply.seedMessage)
        } catch {
            JarvisClientLog.record("route", "continue failed (\(type(of: error)))", path: "/bridge/continue")
            return .failed
        }
    }

    /// Maestro's stub bridge (`JarvisCallEndpoints.qaBridgeOverride`) answers for the box in a Debug build.
    private static var reachesTheBox: Bool {
        testBridge != nil || JarvisCallEndpoints.qaBridgeOverride != nil || JarvisBotRouting.asksTheBox(at: JarvisServer.address)
    }

    private static func post(_ route: String, _ body: Data) async throws -> (Int, Data) {
        if let testBridge { return try await testBridge(route, body) }
        let token = JarvisCallEndpoints.qaBridgeOverride == nil ? try await JarvisVoiceAuth.shared.validAccessToken() : "qa-stub"
        var request = URLRequest(postTo: JarvisCallEndpoints.bridge.appendingPathComponent(route))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        return (status, data)
    }

    private static func withTimeout<T: Sendable>(_ limit: Duration,
                                                 _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
    }
}
