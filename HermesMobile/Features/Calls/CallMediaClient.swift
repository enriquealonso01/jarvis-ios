import AVFoundation
import Foundation
import Security

/// The media under one JARVIS call. Two implementations, chosen once per launch by
/// `JarvisCallMediaFlag`: `WebRTCClient` (the voice gateway's offer and answer, the original path)
/// and `LiveKitCallClient` (a LiveKit room with the voice worker's agent, design 4.7). CallManager
/// owns CallKit, the call log and the screen's state; the client owns the media.
@MainActor
protocol CallMediaClient: AnyObject {
    var isMuted: Bool { get }
    var isHeld: Bool { get }
    func setMuted(_ muted: Bool)
    func setHeld(_ held: Bool)
    /// Ends the media for good; the client reports nothing after it.
    func hangup()
}

extension WebRTCClient: CallMediaClient {}

/// Which media stack this launch's calls use.
enum JarvisCallMedia: String, Sendable {
    case livekit, webrtc
}

/// `GET /voice/config` on the JARVIS host (no credentials):
/// `{"phone_media": "livekit" | "webrtc", "token": "/voice/token", "hangup": "/voice/hangup", "health": "/voice/health"}`.
struct JarvisVoiceConfig: Equatable, Sendable {
    var media: JarvisCallMedia
    var tokenPath: String
    var hangupPath: String
    var healthPath: String

    /// What a launch uses when the host's answer can't be read: LiveKit, at the contract's paths.
    static let compiledDefault = JarvisVoiceConfig(media: .livekit, tokenPath: "/voice/token",
                                                   hangupPath: "/voice/hangup", healthPath: "/voice/health")

    /// The config in a body, nil when it is not one (no `phone_media` this build knows).
    static func parse(_ data: Data) -> JarvisVoiceConfig? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = object["phone_media"] as? String,
              let media = JarvisCallMedia(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        else { return nil }
        func path(_ key: String, _ fallback: String) -> String {
            guard let value = object[key] as? String, value.hasPrefix("/") else { return fallback }
            return value
        }
        return JarvisVoiceConfig(media: media,
                                 tokenPath: path("token", compiledDefault.tokenPath),
                                 hangupPath: path("hangup", compiledDefault.hangupPath),
                                 healthPath: path("health", compiledDefault.healthPath))
    }

    /// The launch's config from the read's outcome: a 200 with a config, else the compiled default.
    static func launchValue(status: Int?, body: Data?) -> JarvisVoiceConfig {
        guard status == 200, let body, let config = parse(body) else { return compiledDefault }
        return config
    }
}

/// Reads `/voice/config` once at launch (3 s, no credentials) and keeps the answer for the app's
/// life, so one launch starts only one WebRTC stack and a bad build falls back by a server flag
/// (`echo webrtc > /var/lib/jarvis-voice/phone_media` on the box) without a new TestFlight.
enum JarvisCallMediaFlag {
    static let readTimeout: TimeInterval = 3

    private static let lock = NSLock()
    nonisolated(unsafe) private static var resolved: JarvisVoiceConfig?
    nonisolated(unsafe) private static var waiters: [CheckedContinuation<JarvisVoiceConfig, Never>] = []
    nonisolated(unsafe) private static var started = false

    /// The launch's config once read; nil during the read (at most its 3 s).
    static var current: JarvisVoiceConfig? { lock.withLock { resolved } }

    /// Starts the launch read. Later calls do nothing.
    static func loadAtLaunch() {
        let first = lock.withLock { () -> Bool in
            defer { started = true }
            return !started
        }
        guard first else { return }
        Task.detached(priority: .userInitiated) {
            settle(await fetch())
        }
    }

    /// The launch's config, waiting for the read when it is still under way.
    static func resolve() async -> JarvisVoiceConfig {
        loadAtLaunch()
        if let current { return current }
        return await withCheckedContinuation { continuation in
            let ready: JarvisVoiceConfig? = lock.withLock {
                if let resolved { return resolved }
                waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private static func settle(_ config: JarvisVoiceConfig) {
        // Prepared before anyone can read the answer, so no room starts on an unprepared SDK.
        if config.media == .livekit { LiveKitCallClient.prepareAtLaunch() }
        let waiting: [CheckedContinuation<JarvisVoiceConfig, Never>] = lock.withLock {
            guard resolved == nil else { return [] }
            resolved = config
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume(returning: config) }
        JarvisClientLog.trace("call: media this launch is \(config.media.rawValue)")
    }

    private static func fetch() async -> JarvisVoiceConfig {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = readTimeout
        configuration.timeoutIntervalForResource = readTimeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: JarvisVoiceAPI.url(for: "/voice/config"))
        request.setValue(JarvisClientLog.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request) else {
            return JarvisVoiceConfig.launchValue(status: nil, body: nil)
        }
        return JarvisVoiceConfig.launchValue(status: (response as? HTTPURLResponse)?.statusCode, body: data)
    }
}

/// The chat a call was started from: its Hermes Profile and stored session key. The host joins
/// the call to that chat, so the call is the same conversation in voice.
struct CallChatLink: Equatable, Sendable {
    let profile: String?
    let session: String
}

/// `POST /voice/token` and `POST /voice/hangup` on the JARVIS host, with the voice Bearer
/// (`JarvisVoiceAuth`) and `X-JV: 1`.
@MainActor
enum JarvisVoiceAPI {
    /// `{"url": "wss://…", "token": "<LiveKit JWT, valid 2 min>", "call_id": "<id>"}`.
    struct Grant: Equatable, Sendable {
        let url: String
        let token: String
        let callID: String
    }

    enum Failure: LocalizedError, Equatable {
        /// 401: the host refused the Bearer even after a fresh one.
        case signInAgain
        /// 503 with the host's reason.
        case unavailable(String)
        /// 429.
        case tooManyCalls
        case http(Int)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .signInAgain: return "JARVIS refused this phone's sign-in. Sign in to JARVIS again."
            case .unavailable(let why): return "JARVIS voice isn't available: \(why)"
            case .tooManyCalls: return "Too many calls just now. Try again in a minute."
            case .http(let status): return "The voice line couldn't start (HTTP \(status))."
            case .badResponse: return "The voice line couldn't start (unexpected answer)."
            }
        }
    }

    /// What a `/voice/token` answer means.
    nonisolated static func grant(status: Int, body: Data) -> Result<Grant, Failure> {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch status {
        case 200...299:
            guard let url = text(object["url"]), let token = text(object["token"]),
                  let callID = text(object["call_id"]) else { return .failure(.badResponse) }
            return .success(Grant(url: url, token: token, callID: callID))
        case 401: return .failure(.signInAgain)
        case 429: return .failure(.tooManyCalls)
        case 503: return .failure(.unavailable(text(object["error"]) ?? "the voice worker is not running"))
        default: return .failure(.http(status))
        }
    }

    /// The `/voice/token` body: `surface`, a `reason` only when there is one, and the `chat` a
    /// call started from (`{"profile", "session"}`, the general Profile as `default`).
    nonisolated static func grantBody(reason: String, chat: CallChatLink? = nil) -> [String: Any] {
        var body: [String: Any] = ["surface": "ios"]
        if !reason.isEmpty { body["reason"] = reason }
        if let chat {
            let profile = chat.profile.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
            body["chat"] = ["profile": profile, "session": chat.session]
        }
        return body
    }

    /// A room for this call. A 401 gets one fresh Bearer and one retry.
    static func requestGrant(reason: String, chat: CallChatLink? = nil, path: String) async throws -> Grant {
        let json = try JSONSerialization.data(withJSONObject: grantBody(reason: reason, chat: chat))
        var bearer = try await JarvisVoiceAuth.shared.validAccessToken()
        for attempt in 0..<2 {
            let (status, data) = try await post(path, json: json, bearer: bearer, timeout: 15)
            switch grant(status: status, body: data) {
            case .success(let grant):
                return grant
            case .failure(.signInAgain) where attempt == 0:
                bearer = try await JarvisVoiceAuth.shared.renewedAccessToken()
            case .failure(let failure):
                JarvisClientLog.record("call", "voice token refused: \(failure)", path: path)
                throw failure
            }
        }
        throw Failure.signInAgain
    }

    /// Best effort: the host deletes the room.
    static func hangup(callID: String, path: String) async {
        guard let json = try? JSONSerialization.data(withJSONObject: ["call_id": callID]),
              let bearer = try? await JarvisVoiceAuth.shared.validAccessToken() else { return }
        _ = try? await post(path, json: json, bearer: bearer, timeout: 10)
    }

    /// A host path (`/voice/token`) on the JARVIS host.
    nonisolated static func url(for path: String) -> URL {
        URL(string: path, relativeTo: JarvisServer.address)?.absoluteURL
            ?? JarvisServer.address.appendingPathComponent(path)
    }

    private static func post(_ path: String, json: Data, bearer: String, timeout: TimeInterval) async throws -> (Int, Data) {
        var request = URLRequest(url: url(for: path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("1", forHTTPHeaderField: "X-JV")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.httpBody = json
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
    }

    nonisolated private static func text(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

/// The agent's `lk.agent.state` participant attribute, as the `CallManager.callState` strings
/// `JarvisVoicePhase.from` reads.
enum JarvisAgentState {
    static let attribute = "lk.agent.state"

    /// listening → `active`, thinking → `active · working`, speaking → `active · speaking`; nil for
    /// a state that does not answer the call (initializing, idle, one a newer worker added).
    static func callState(for agentState: String?) -> String? {
        switch agentState {
        case "listening": return "active"
        case "thinking": return "active · working"
        case "speaking": return "active · speaking"
        default: return nil
        }
    }
}

/// The line the voice screen shows, from `lk.transcription` text streams (attribute
/// `lk.segment_id`): chunks of one stream add up; a new stream for the same segment replaces it.
struct JarvisTranscriptLine {
    private(set) var text = ""
    private var segmentID: String?
    private var streamID: String?

    mutating func add(chunk: String, segmentID: String, streamID: String) -> String {
        if segmentID == self.segmentID, streamID == self.streamID {
            text += chunk
        } else {
            self.segmentID = segmentID
            self.streamID = streamID
            text = chunk
        }
        return text
    }
}

/// Before the first unlock after a reboot the Keychain can't give the voice Bearer, so a JARVIS
/// call answered then must not ask for a room: it says "Unlock once, sir." and ends.
enum JarvisCallBearerGate: Equatable {
    case proceed, unlockFirst

    static func decide(keychainStatus: OSStatus) -> JarvisCallBearerGate {
        keychainStatus == errSecInteractionNotAllowed ? .unlockFirst : .proceed
    }

    /// What the user is told: the call log's reason when a call ends at the gate, and the line a
    /// Shortcut that could not call shows in its place.
    static let unlockFirstLine = "Unlock your iPhone once after a restart, then JARVIS can call."
}

/// One spoken line on the call's audio (the "Unlock once, sir." of a call answered before the
/// first unlock), then `finished`. A line that never reports its end still finishes after 6 s.
@MainActor
final class JarvisLocalLine: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var finished: (() -> Void)?

    func speak(_ line: String, then finished: @escaping () -> Void) {
        self.finished = finished
        synthesizer.delegate = self
        let utterance = AVSpeechUtterance(string: line)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-GB")
        synthesizer.speak(utterance)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.finish()
        }
    }

    private func finish() {
        guard let finished else { return }
        self.finished = nil
        finished()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }
}
