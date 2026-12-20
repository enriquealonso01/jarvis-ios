import Foundation

/// What the JARVIS Watch and the iPhone say to each other over WatchConnectivity.
///
/// The phone is the relay. It holds the sign-in and the signing key, so the Watch asks it to
/// read, to send and to answer, and the phone answers with what the server said. The iPhone app
/// and `JarvisWatchApp` both compile this file, so it is Foundation only and owns no phone model.
enum WatchMessage: Equatable, Sendable {
    // The Watch asks.
    /// The Watch launched or came back: its own PushKit token, when it has one.
    case hello(watchToken: String?)
    /// Asks for a fresh snapshot.
    case fetch
    case voiceNote(WatchVoiceNote)
    case answer(requestID: String, choiceID: String)
    case call(WatchCallEvent)

    // The phone answers.
    case snapshot(WatchSnapshot)
    case voiceNoteResult(id: String, outcome: WatchSendOutcome)
    case answerResult(requestID: String, choiceID: String, outcome: WatchAnswerOutcome)
    case callState(WatchCallState)
}

extension WatchMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, watchToken, note = "voiceNote", requestID, choiceID, call, snapshot, noteID
        case outcome, answerOutcome, callState
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let token):
            try container.encode("hello", forKey: .type)
            try container.encodeIfPresent(token, forKey: .watchToken)
        case .fetch:
            try container.encode("fetch", forKey: .type)
        case .voiceNote(let note):
            try container.encode("voiceNote", forKey: .type)
            try container.encode(note, forKey: .note)
        case .answer(let requestID, let choiceID):
            try container.encode("answer", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(choiceID, forKey: .choiceID)
        case .call(let event):
            try container.encode("call", forKey: .type)
            try container.encode(event, forKey: .call)
        case .snapshot(let snapshot):
            try container.encode("snapshot", forKey: .type)
            try container.encode(snapshot, forKey: .snapshot)
        case .voiceNoteResult(let id, let outcome):
            try container.encode("voiceNoteResult", forKey: .type)
            try container.encode(id, forKey: .noteID)
            try container.encode(outcome, forKey: .outcome)
        case .answerResult(let requestID, let choiceID, let outcome):
            try container.encode("answerResult", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(choiceID, forKey: .choiceID)
            try container.encode(outcome, forKey: .answerOutcome)
        case .callState(let state):
            try container.encode("callState", forKey: .type)
            try container.encode(state, forKey: .callState)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "hello":
            self = .hello(watchToken: try container.decodeIfPresent(String.self, forKey: .watchToken))
        case "fetch":
            self = .fetch
        case "voiceNote":
            self = .voiceNote(try container.decode(WatchVoiceNote.self, forKey: .note))
        case "answer":
            self = .answer(requestID: try container.decode(String.self, forKey: .requestID),
                           choiceID: try container.decode(String.self, forKey: .choiceID))
        case "call":
            self = .call(try container.decode(WatchCallEvent.self, forKey: .call))
        case "snapshot":
            self = .snapshot(try container.decode(WatchSnapshot.self, forKey: .snapshot))
        case "voiceNoteResult":
            self = .voiceNoteResult(id: try container.decode(String.self, forKey: .noteID),
                                     outcome: try container.decode(WatchSendOutcome.self, forKey: .outcome))
        case "answerResult":
            self = .answerResult(requestID: try container.decode(String.self, forKey: .requestID),
                                 choiceID: try container.decode(String.self, forKey: .choiceID),
                                 outcome: try container.decode(WatchAnswerOutcome.self, forKey: .answerOutcome))
        case "callState":
            self = .callState(try container.decode(WatchCallState.self, forKey: .callState))
        default:
            // A message this build does not know: nothing to do with it.
            throw DecodingError.dataCorruptedError(forKey: CodingKeys.type, in: container,
                                                   debugDescription: "unknown Watch message")
        }
    }

    /// The WatchConnectivity payload, a property-list dictionary.
    var dictionary: [String: Any] {
        let data = try? JSONEncoder().encode(self)
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
    }

    /// The message in a dictionary the other side sent. Nil for anything unreadable or unknown,
    /// which the receiver drops.
    init?(dictionary: [AnyHashable: Any]) {
        guard let object = dictionary as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let message = try? JSONDecoder().decode(WatchMessage.self, from: data) else { return nil }
        self = message
    }
}

/// Everything the Watch's home shows, as the phone last read it.
struct WatchSnapshot: Codable, Equatable, Sendable {
    /// False when the phone has no JARVIS sign-in: the Watch then says to open JARVIS on the iPhone.
    var signedIn = true
    var sessions: [WatchSession] = []
    /// One list, newest first: the box's approvals and the runtime's, from every session.
    var requests: [WatchRequest] = []
    var call = WatchCallState.idle
}

/// A chat the Watch can send a voice note to.
struct WatchSession: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The stored session key `session.resume` takes.
    let id: String
    let profile: String
    let title: String
    /// The last line, as the phone's list shows it.
    let preview: String
}

/// One request waiting for the owner, whichever side filed it. The Watch shows it and offers
/// `choices`; an answer names the request by `id` and the choice by its id.
struct WatchRequest: Codable, Equatable, Sendable, Identifiable {
    /// What is being approved, for the label above the title.
    enum Kind: String, Codable, Sendable {
        /// A JARVIS box decision: Approve or Deny.
        case approval
        /// A JARVIS box action: Dismiss or Submit.
        case action
        /// A command the agent's runtime wants to run.
        case command
        /// A command whose subject is a web link.
        case link
        /// A command the host's security check flagged.
        case securityFinding
    }

    struct Choice: Codable, Equatable, Sendable, Identifiable {
        /// What goes back to the phone: a box decision's word, or the host's choice word.
        let id: String
        /// The words the phone shows for it, in the phone's language.
        let label: String
    }

    /// `box:<id>` for a JARVIS box approval, `run:<session>:<request>` for a runtime one. The
    /// phone reads the kind and both ids back from it, so an answer needs no other lookup.
    let id: String
    let kind: Kind
    let title: String
    /// The box's evidence, or the host's reason for a command.
    let detail: String
    /// What the answer covers: the action's `type · subject`, the command, or nothing.
    let subject: String
    /// The chat that filed it.
    let session: String
    let choices: [Choice]
    /// What Allow session covers, or why this one has to be answered on the phone.
    let footer: String?
    let createdAt: Date?
    let deadline: Date?
}

extension WatchRequest {
    private enum CodingKeys: String, CodingKey {
        case id, kind, title, detail, subject, session, choices, footer, createdAt, deadline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .command
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        choices = try c.decodeIfPresent([Choice].self, forKey: .choices) ?? []
        footer = try c.decodeIfPresent(String.self, forKey: .footer)
        createdAt = try c.decodeEpoch(forKey: .createdAt)
        deadline = try c.decodeEpoch(forKey: .deadline)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encode(detail, forKey: .detail)
        try c.encode(subject, forKey: .subject)
        try c.encode(session, forKey: .session)
        try c.encode(choices, forKey: .choices)
        try c.encodeIfPresent(footer, forKey: .footer)
        try c.encodeEpoch(createdAt, forKey: .createdAt)
        try c.encodeEpoch(deadline, forKey: .deadline)
    }
}

/// The two shapes a `WatchRequest` id takes.
enum WatchRequestID {
    static func box(_ id: String) -> String { "box:" + id }

    static func runtime(sessionID: String, requestID: String) -> String { "run:\(sessionID):\(requestID)" }

    /// The box approval's id, when `wireID` names one.
    static func boxID(_ wireID: String) -> String? {
        wireID.hasPrefix("box:") ? String(wireID.dropFirst(4)) : nil
    }

    /// The live session and the request inside it, when `wireID` names a runtime approval.
    static func runtime(_ wireID: String) -> (sessionID: String, requestID: String)? {
        let rest = wireID.hasPrefix("run:") ? Array(wireID.dropFirst(4)) : []
        guard let split = rest.firstIndex(of: ":") else { return nil }
        let sessionID = String(rest[..<split]), requestID = String(rest[rest.index(after: split)...])
        return sessionID.isEmpty || requestID.isEmpty ? nil : (sessionID, requestID)
    }
}

/// What the server said about an answer from the Watch.
enum WatchAnswerOutcome: Codable, Equatable, Sendable {
    /// The server took the answer. The request is gone.
    case sent
    /// The answer did not go through. The sentence is the bridge's or the host's own, or why the
    /// phone could not send it. The request stays.
    case failed(String)
    /// Nothing was left to answer: another surface answered it first, or it expired.
    case resolvedElsewhere
    /// The answer may have reached the server, but no verdict came back. Check the chat before
    /// answering again.
    case uncertain(String)

    private enum CodingKeys: String, CodingKey { case outcome, reason }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sent: try c.encode("sent", forKey: .outcome)
        case .failed(let reason):
            try c.encode("failed", forKey: .outcome)
            try c.encode(reason, forKey: .reason)
        case .resolvedElsewhere: try c.encode("resolvedElsewhere", forKey: .outcome)
        case .uncertain(let reason):
            try c.encode("uncertain", forKey: .outcome)
            try c.encode(reason, forKey: .reason)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .outcome) {
        case "sent": self = .sent
        case "failed": self = .failed(try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        case "resolvedElsewhere": self = .resolvedElsewhere
        case "uncertain": self = .uncertain(try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        default: throw DecodingError.dataCorruptedError(forKey: CodingKeys.outcome, in: c, debugDescription: "unknown outcome")
        }
    }
}

/// What the phone said about a voice note from the Watch.
enum WatchSendOutcome: Codable, Equatable, Sendable {
    case sent
    /// The note was not sent. The sentence says why, in the phone's words.
    case failed(String)

    private enum CodingKeys: String, CodingKey { case outcome, reason }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sent: try c.encode("sent", forKey: .outcome)
        case .failed(let reason):
            try c.encode("failed", forKey: .outcome)
            try c.encode(reason, forKey: .reason)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .outcome) {
        case "sent": self = .sent
        case "failed": self = .failed(try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        default: throw DecodingError.dataCorruptedError(forKey: CodingKeys.outcome, in: c, debugDescription: "unknown outcome")
        }
    }
}

/// A note recorded on the Watch, already words: its audio never leaves the Watch. The phone
/// submits the transcript to `session`'s chat as the user's own message.
struct WatchVoiceNote: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let transcript: String
    let session: WatchSession
    let createdAt: Date

    init(id: String = UUID().uuidString, transcript: String, session: WatchSession, createdAt: Date = Date()) {
        self.id = id
        self.transcript = transcript
        self.session = session
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, transcript, session, createdAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        transcript = try c.decode(String.self, forKey: .transcript)
        session = try c.decode(WatchSession.self, forKey: .session)
        createdAt = try c.decodeEpoch(forKey: .createdAt) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(session, forKey: .session)
        try c.encodeEpoch(createdAt, forKey: .createdAt)
    }
}

/// Notes the Watch wrote down while the iPhone was out of reach, oldest first. Each leaves as
/// the phone takes it; a note the phone refuses is not kept, its reason is shown instead.
struct WatchVoiceNoteOutbox: Equatable {
    /// How many notes wait at most. A full outbox refuses a new note and says so, rather than
    /// dropping one the owner was told was kept.
    static let limit = 20
    private(set) var notes: [WatchVoiceNote] = []

    var isFull: Bool { notes.count >= Self.limit }

    /// Adds `note` unless the outbox is full. A note sent again replaces the one it repeats.
    mutating func enqueue(_ note: WatchVoiceNote) -> Bool {
        notes.removeAll { $0.id == note.id }
        guard notes.count < Self.limit else { return false }
        notes.append(note)
        return true
    }

    mutating func remove(id: String) { notes.removeAll { $0.id == id } }

    static func load(from url: URL) -> WatchVoiceNoteOutbox? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WatchVoiceNoteOutbox.self, from: data)
    }

    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

extension WatchVoiceNoteOutbox: Codable {}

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
}

/// The bridge's pushes as the Watch reads them.
enum WatchCallPush {
    /// The `call_id` of the push `POST /bridge/call/ended` sends:
    /// `{"aps": {"content-available": 1}, "jarvis": {"kind": "call", "event": "ended", "call_id": …}}`.
    /// Nil for any other push.
    static func endedCallID(_ userInfo: [AnyHashable: Any]) -> String? {
        let jarvis = userInfo["jarvis"] as? [String: Any]
        guard jarvis?["kind"] as? String == "call", jarvis?["event"] as? String == "ended" else { return nil }
        return (jarvis?["call_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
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

// MARK: - Dates on the wire

/// Seconds since 1970, as the phone writes them; JSONSerialization carries a number.
extension KeyedEncodingContainer {
    mutating func encodeEpoch(_ date: Date?, forKey key: Key) throws {
        try encodeIfPresent(date.map { $0.timeIntervalSince1970 }, forKey: key)
    }
}

extension KeyedDecodingContainer {
    func decodeEpoch(forKey key: Key) throws -> Date? {
        try decodeIfPresent(Double.self, forKey: key).map(Date.init(timeIntervalSince1970:))
    }
}
