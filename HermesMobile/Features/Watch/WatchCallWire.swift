import Foundation

/// The call half of the Watch's wire: what the Watch asks of the phone's live call, how the
/// phone mirrors it for the wrist, and how the bridge's call pushes are read. Like the rest
/// of the wire (`WatchWire.swift`), the iPhone app and `JarvisWatchApp` both compile it.

/// What the Watch asks of the phone's live call. The phone keeps the media; the Watch only steers.
enum WatchCallEvent: Codable, Equatable, Sendable {
    case answer(callID: String)
    case end(callID: String)
    case mute(callID: String, muted: Bool)

    private enum CodingKeys: String, CodingKey { case event, callID, muted }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .answer(let callID):
            try c.encode("answer", forKey: .event)
            try c.encode(callID, forKey: .callID)
        case .end(let callID):
            try c.encode("end", forKey: .event)
            try c.encode(callID, forKey: .callID)
        case .mute(let callID, let muted):
            try c.encode("mute", forKey: .event)
            try c.encode(callID, forKey: .callID)
            try c.encode(muted, forKey: .muted)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .event) {
        case "answer": self = .answer(callID: try c.decode(String.self, forKey: .callID))
        case "end": self = .end(callID: try c.decode(String.self, forKey: .callID))
        case "mute": self = .mute(callID: try c.decode(String.self, forKey: .callID), muted: try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false)
        default: throw DecodingError.dataCorruptedError(forKey: CodingKeys.event, in: c, debugDescription: "unknown call event")
        }
    }

    var callID: String {
        switch self {
        case .answer(let callID), .end(let callID), .mute(let callID, _): callID
        }
    }
}

/// The phone's call, mirrored to the Watch. The audio stays on the iPhone; the Watch shows the
/// transcript and holds Mute and End.
struct WatchCallState: Codable, Equatable, Sendable {
    /// The push's `call_id`: the phone's live push call, or the one it ended last, so the Watch
    /// can tell which of its calls a state closes. Nil when the phone has no push call to name.
    let callID: String?
    /// The phone's own words for it: `idle`, `ringing`, `connecting`, `active`, `active · speaking`, `failed: …`.
    let state: String
    let muted: Bool
    let transcript: String?

    static let idle = WatchCallState(callID: nil, state: "idle", muted: false, transcript: nil)

    init(callID: String?, state: String, muted: Bool, transcript: String?) {
        self.callID = callID
        self.state = state
        self.muted = muted
        self.transcript = transcript
    }

    private enum CodingKeys: String, CodingKey { case callID, state, muted, transcript }

    /// Tolerant: a missing field is its idle value, so an older phone's message still reads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        callID = try c.decodeIfPresent(String.self, forKey: .callID)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "idle"
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        transcript = try c.decodeIfPresent(String.self, forKey: .transcript)
    }

    /// Connecting or live.
    var isUp: Bool { callID != nil && (state == "connecting" || state.hasPrefix("active")) }
    /// Over, one way or another: the phone has no push call to name, or said this one is idle or
    /// failed. A push call keeps its id after it ends, so a Watch ringing that id knows the
    /// phone closed it; a state for another id is another call, and no concern of the Watch's.
    var isEnded: Bool { callID == nil || state == "idle" || state.hasPrefix("failed") }

    /// Whether this mirror ends the call the Watch tracks as `trackedID`. A mirror for its id
    /// ends it when that call is over. A mirror that names no call at all ends it only when the
    /// Watch had answered or was following it (`isAnswered`) and the phone says idle or failed:
    /// the phone then has no call the Watch could still be on. That is what a phone that
    /// restarted says (it no longer remembers the id); read as "another call", it left the
    /// Watch holding a call that was over, and every tap from outside was dropped for it. A
    /// ring is not ended by it: a stale idle cannot drop a fresh ring, which rings out by itself.
    func ends(trackedID: String, isAnswered: Bool) -> Bool {
        guard let id = callID else { return isAnswered && (state == "idle" || state.hasPrefix("failed")) }
        return id == trackedID && isEnded
    }
}

/// What a re-delivered call push means for a Watch that may already know that call. APNs is
/// at-least-once and the bridge retries, so the same `call_id` can arrive while it is ringing,
/// and after it ended. These are the phone's `CallManager` rules, without CallKit.
struct WatchCallRedelivery: Equatable {
    enum Verdict: Equatable {
        /// A call this Watch has not seen: ring it.
        case ring
        /// Report a call to CallKit and end it at once (iOS and watchOS both require every VoIP
        /// push to reach CallKit): this call just ended here, or another call is live.
        case reportEnded
        /// Report again under the ringing call's uuid: the same call is already ringing.
        case reportDuplicate
    }

    /// A call seen ended within this long is not rung again.
    static let window: TimeInterval = 10 * 60

    private(set) var recentlyEnded: [String: Date] = [:]

    /// `ringingCallID` is the call now ringing or live on this Watch, if any.
    mutating func verdict(for callID: String, ringingCallID: String?, now: Date = Date()) -> Verdict {
        recentlyEnded = recentlyEnded.filter { now.timeIntervalSince($0.value) < Self.window }
        if recentlyEnded[callID] != nil { return .reportEnded }
        guard let ringingCallID else { return .ring }
        return ringingCallID == callID ? .reportDuplicate : .reportEnded
    }

    /// Called when a call ends here, so a late push for it does not ring again.
    mutating func rememberEnded(_ callID: String, now: Date = Date()) {
        recentlyEnded[callID] = now
    }
}
