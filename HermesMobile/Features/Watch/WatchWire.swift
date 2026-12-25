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
    /// Words for a chat: a quick reply, or a dictated note from a Watch on an older build. A
    /// recorded note is no message: its clip crosses as a file (`WatchClip`).
    case voiceNote(WatchVoiceNote)
    case answer(requestID: String, choiceID: String)
    case call(WatchCallEvent)
    /// The Watch's word on how the owner slept (`WatchReadiness`) and the day it was read for
    /// (`WatchReadiness.dayKey`), for the phone to hand to the bridge. The day is what keeps an
    /// old word from passing for today's: the phone and the bridge each take it only on that day.
    case readiness(WatchReadiness, day: String?)
    /// Asks for the end of a chat, to read it on the wrist.
    case readChat(WatchSession)
    /// A few lines of the Watch's own trace (`WatchTrace`), for the phone to keep in the log it
    /// uploads (category `watchapp`). Counts and names only, never a message's words. A phone on
    /// an older build does not know it and drops it.
    case log([String])

    // The phone answers.
    case snapshot(WatchSnapshot)
    /// `session` is the chat the note went to when the Watch named none (the phone's newest);
    /// nil when the Watch named it, or from a phone on an older build.
    case voiceNoteResult(id: String, outcome: WatchSendOutcome, session: WatchSession? = nil)
    case answerResult(requestID: String, choiceID: String, outcome: WatchAnswerOutcome)
    case callState(WatchCallState)
    /// Whether the phone handed the Watch's readiness word to the bridge.
    case readinessResult(sent: Bool)
    case chat(WatchChat)
    /// What became of a recorded note. A Watch on an older build records none, and drops it.
    case clipResult(WatchClipResult)
}

extension WatchMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, watchToken, note = "voiceNote", requestID, choiceID, call, snapshot, noteID
        case outcome, answerOutcome, callState, state, day, sent, session, chat, lines, clip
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
        case .voiceNoteResult(let id, let outcome, let session):
            try container.encode("voiceNoteResult", forKey: .type)
            try container.encode(id, forKey: .noteID)
            try container.encode(outcome, forKey: .outcome)
            try container.encodeIfPresent(session, forKey: .session)
        case .log(let lines):
            try container.encode("log", forKey: .type)
            try container.encode(lines, forKey: .lines)
        case .answerResult(let requestID, let choiceID, let outcome):
            try container.encode("answerResult", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(choiceID, forKey: .choiceID)
            try container.encode(outcome, forKey: .answerOutcome)
        case .callState(let state):
            try container.encode("callState", forKey: .type)
            try container.encode(state, forKey: .callState)
        case .readiness(let readiness, let day):
            try container.encode("readiness", forKey: .type)
            try container.encode(readiness.rawValue, forKey: .state)
            try container.encodeIfPresent(day, forKey: .day)
        case .readinessResult(let sent):
            try container.encode("readinessResult", forKey: .type)
            try container.encode(sent, forKey: .sent)
        case .readChat(let session):
            try container.encode("readChat", forKey: .type)
            try container.encode(session, forKey: .session)
        case .chat(let chat):
            try container.encode("chat", forKey: .type)
            try container.encode(chat, forKey: .chat)
        case .clipResult(let result):
            try container.encode("clipResult", forKey: .type)
            try container.encode(result, forKey: .clip)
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
                                     outcome: try container.decode(WatchSendOutcome.self, forKey: .outcome),
                                     // Tolerant: a phone on an older build names no chat.
                                     session: try? container.decodeIfPresent(WatchSession.self, forKey: .session))
        case "log":
            self = .log((try? container.decodeIfPresent([String].self, forKey: .lines)) ?? [])
        case "answerResult":
            self = .answerResult(requestID: try container.decode(String.self, forKey: .requestID),
                                 choiceID: try container.decode(String.self, forKey: .choiceID),
                                 outcome: try container.decode(WatchAnswerOutcome.self, forKey: .answerOutcome))
        case "callState":
            self = .callState(try container.decode(WatchCallState.self, forKey: .callState))
        case "readiness":
            // A word this build does not know is nothing to say, not a message to drop. A word
            // a Watch on an older build sends has no day: it reads, and says nothing for today.
            self = .readiness(WatchReadiness(rawValue: try container.decode(String.self, forKey: .state)) ?? .unknown,
                              day: try container.decodeIfPresent(String.self, forKey: .day))
        case "readinessResult":
            self = .readinessResult(sent: try container.decode(Bool.self, forKey: .sent))
        case "readChat":
            self = .readChat(try container.decode(WatchSession.self, forKey: .session))
        case "chat":
            self = .chat(try container.decode(WatchChat.self, forKey: .chat))
        case "clipResult":
            self = .clipResult(try container.decode(WatchClipResult.self, forKey: .clip))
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

extension WatchSnapshot {
    /// The requests in this snapshot that `previous` did not hold: what a Watch that is not
    /// showing has not been told of, and is woken for.
    func arrivals(since previous: WatchSnapshot?) -> [WatchRequest] {
        let known = Set(previous?.requests.map(\.id) ?? [])
        return requests.filter { !known.contains($0.id) }
    }
}

/// A chat the Watch can send a voice note to.
struct WatchSession: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The stored session key `session.resume` takes.
    let id: String
    let profile: String
    let title: String
    /// The chat's opening words, as the host's list gives them.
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

/// A note recorded on the Watch: what crosses beside its audio, as the metadata of the
/// `WCSession` file transfer. The phone transcribes the clip on the JARVIS host, as it does its
/// own Quick Voice's, and answers with a `WatchClipResult` carrying the same id.
struct WatchClip: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let recordedAt: Date
    /// Ask JARVIS: the Watch opens the new chat and reads its answer aloud.
    let isAsk: Bool
    /// The chat it replies to. Nil opens a new chat.
    let session: WatchSession?

    init(id: String = UUID().uuidString, recordedAt: Date = Date(), isAsk: Bool = false, session: WatchSession? = nil) {
        self.id = id
        self.recordedAt = recordedAt
        self.isAsk = isAsk
        self.session = session
    }

    private enum CodingKeys: String, CodingKey { case id, recordedAt, isAsk = "ask", session }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        recordedAt = (try? c.decodeEpoch(forKey: .recordedAt)) ?? Date()
        isAsk = (try? c.decodeIfPresent(Bool.self, forKey: .isAsk)) ?? false
        session = try? c.decodeIfPresent(WatchSession.self, forKey: .session)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeEpoch(recordedAt, forKey: .recordedAt)
        try c.encode(isAsk, forKey: .isAsk)
        try c.encodeIfPresent(session, forKey: .session)
    }

    /// The file transfer's metadata, a property-list dictionary.
    var metadata: [String: Any] {
        let data = try? JSONEncoder().encode(self)
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
    }

    /// The clip a received file's metadata describes. One it cannot read is still a note somebody
    /// spoke: it opens a new chat, under its file's own name, which is the id.
    init(metadata: [String: Any]?, fileName: String) {
        let data = metadata.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        self = data.flatMap { try? JSONDecoder().decode(WatchClip.self, from: $0) }
            ?? WatchClip(id: (fileName as NSString).deletingPathExtension)
    }
}

/// What the phone did with a recorded note.
struct WatchClipResult: Codable, Equatable, Sendable {
    /// The clip's.
    let id: String
    let outcome: WatchSendOutcome
    /// The chat the note went to: the new one, or the one it replied to. Nil when it went nowhere.
    let session: WatchSession?
    /// The words the host heard, as they read in the chat, for the Watch to know the answer to them.
    let transcript: String
    /// The clip's own, so a Watch app that was closed meanwhile still knows what was asked.
    let isAsk: Bool
    /// The note surely never reached JARVIS: the same clip may be sent again.
    let mayRetry: Bool

    init(id: String, outcome: WatchSendOutcome, session: WatchSession? = nil, transcript: String = "",
         isAsk: Bool = false, mayRetry: Bool = false) {
        self.id = id
        self.outcome = outcome
        self.session = session
        self.transcript = transcript
        self.isAsk = isAsk
        self.mayRetry = mayRetry
    }

    private enum CodingKeys: String, CodingKey { case id, outcome, session, transcript, isAsk = "ask", mayRetry }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        outcome = try c.decode(WatchSendOutcome.self, forKey: .outcome)
        session = try? c.decodeIfPresent(WatchSession.self, forKey: .session)
        transcript = (try? c.decodeIfPresent(String.self, forKey: .transcript)) ?? ""
        isAsk = (try? c.decodeIfPresent(Bool.self, forKey: .isAsk)) ?? false
        mayRetry = (try? c.decodeIfPresent(Bool.self, forKey: .mayRetry)) ?? false
    }
}

/// The clips the phone took from the Watch, so none becomes two messages: the system may deliver
/// a file again, and a Watch that heard nothing may ask again. The ids outlive the app; what
/// became of each is kept while it runs, to be said again.
struct WatchClipLedger {
    static let key = "watch.clips.taken"
    static let limit = 200

    enum Verdict: Equatable {
        /// Not seen before: it is to be sent, and counts as taken from here on.
        case new
        /// Taken already. The result, when this run of the app knows it.
        case taken(WatchClipResult?)
    }

    private let defaults: UserDefaults
    private var results: [String: WatchClipResult] = [:]

    init(defaults: UserDefaults) { self.defaults = defaults }

    private var taken: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    mutating func take(_ id: String) -> Verdict {
        let ids = taken
        guard !ids.contains(id) else { return .taken(results[id]) }
        defaults.set(Array((ids + [id]).suffix(Self.limit)), forKey: Self.key)
        return .new
    }

    /// A note that surely went nowhere may come again.
    mutating func settle(_ result: WatchClipResult) {
        if result.mayRetry {
            results[result.id] = nil
            defaults.set(taken.filter { $0 != result.id }, forKey: Self.key)
        } else {
            results[result.id] = result
        }
    }
}

/// Words the Watch sends to a chat as the user's own message: a quick reply, tapped rather than
/// spoken, or a note dictated on an older build of the Watch app. What is spoken on this one
/// crosses as audio (`WatchClip`).
struct WatchVoiceNote: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let transcript: String
    /// The chat it goes to. Nil when the Watch had no chat marked (no snapshot yet, or JARVIS
    /// had none): the phone then sends it to its most recently used chat
    /// (`PhoneWatchLink.destination`). A phone on an older build cannot read a note without one
    /// and answers nothing, which the Watch shows as not sent.
    let session: WatchSession?
    let createdAt: Date
    /// False for a quick reply, which reaches the chat as plain text and not as a voice note.
    let isSpoken: Bool

    init(id: String = UUID().uuidString, transcript: String, session: WatchSession?, createdAt: Date = Date(),
         isSpoken: Bool = true) {
        self.id = id
        self.transcript = transcript
        self.session = session
        self.createdAt = createdAt
        self.isSpoken = isSpoken
    }

    private enum CodingKeys: String, CodingKey { case id, transcript, session, createdAt, isSpoken = "spoken" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        transcript = try c.decode(String.self, forKey: .transcript)
        session = try c.decodeIfPresent(WatchSession.self, forKey: .session)
        createdAt = try c.decodeEpoch(forKey: .createdAt) ?? Date()
        isSpoken = try c.decodeIfPresent(Bool.self, forKey: .isSpoken) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(transcript, forKey: .transcript)
        try c.encodeIfPresent(session, forKey: .session)
        try c.encodeEpoch(createdAt, forKey: .createdAt)
        try c.encode(isSpoken, forKey: .isSpoken)
    }
}

/// Notes the Watch wrote down while the iPhone was out of reach, oldest first. Each leaves as
/// the phone takes it. One the phone refuses stays, with the phone's sentence on it, until the
/// owner sends it again or drops it: it is not sent again on its own.
struct WatchVoiceNoteOutbox: Equatable {
    /// How many notes wait at most. A full outbox refuses a new note and says so, rather than
    /// dropping one the owner was told was kept.
    static let limit = 20
    private(set) var notes: [WatchVoiceNote] = []
    /// Why the phone did not take a note, by its id.
    private(set) var refusals: [String: String] = [:]

    var isFull: Bool { notes.count >= Self.limit }

    /// What still goes out when the iPhone is in reach: the notes the phone did not refuse.
    var unsent: [WatchVoiceNote] { notes.filter { refusals[$0.id] == nil } }

    /// Adds `note` unless the outbox is full. A note sent again replaces the one it repeats.
    mutating func enqueue(_ note: WatchVoiceNote) -> Bool {
        notes.removeAll { $0.id == note.id }
        refusals[note.id] = nil
        guard notes.count < Self.limit else { return false }
        notes.append(note)
        return true
    }

    mutating func remove(id: String) {
        notes.removeAll { $0.id == id }
        refusals[id] = nil
    }

    /// The phone would not take the note: it waits here, and says why.
    mutating func refuse(id: String, reason: String) {
        guard notes.contains(where: { $0.id == id }) else { return }
        refusals[id] = reason
    }

    /// The owner wants a refused note sent after all: it goes with the rest.
    mutating func retry(id: String) { refusals[id] = nil }

    static func load(from url: URL) -> WatchVoiceNoteOutbox? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WatchVoiceNoteOutbox.self, from: data)
    }

    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

extension WatchVoiceNoteOutbox: Codable {
    private enum CodingKeys: String, CodingKey { case notes, refusals }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Tolerant: a file written before refusals were kept still gives its notes.
        notes = (try? c.decode([WatchVoiceNote].self, forKey: .notes)) ?? []
        refusals = (try? c.decode([String: String].self, forKey: .refusals)) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(notes, forKey: .notes)
        try c.encode(refusals, forKey: .refusals)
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
