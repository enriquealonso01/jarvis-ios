import Foundation

/// One message of a chat as the Watch shows it: the owner's or JARVIS's words, as plain text.
struct WatchChatMessage: Codable, Equatable, Sendable, Identifiable {
    enum Role: String, Codable, Sendable {
        case owner
        case jarvis
    }

    /// The most characters of one message that cross to the Watch: about two minutes read aloud.
    static let textLimit = 1_500

    /// The phone's id for the row, the same on every read.
    let id: String
    let role: Role
    let text: String
    /// The text was longer than the Watch carries: the rest is on the phone.
    let isCut: Bool
    let at: Date?

    init(id: String, role: Role, text: String, at: Date?) {
        let words = Self.fitting(text)
        self.id = id
        self.role = role
        self.text = words.text
        self.isCut = words.isCut
        self.at = at
    }

    /// `text` as it crosses: trimmed, and cut at the limit.
    static func fitting(_ text: String) -> (text: String, isCut: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > textLimit else { return (trimmed, false) }
        return (trimmed.prefix(textLimit).trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    private enum CodingKeys: String, CodingKey { case id, role, text, isCut = "cut", at }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        role = try c.decode(Role.self, forKey: .role)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        isCut = try c.decodeIfPresent(Bool.self, forKey: .isCut) ?? false
        at = try c.decodeEpoch(forKey: .at)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(text, forKey: .text)
        try c.encode(isCut, forKey: .isCut)
        try c.encodeEpoch(at, forKey: .at)
    }
}

/// The end of one chat, as the phone read it for the Watch.
struct WatchChat: Equatable, Sendable {
    /// How many messages cross at most, the newest ones.
    static let messageLimit = 10
    /// The most text one chat carries, in bytes: WatchConnectivity refuses a message of 64 KB.
    static let byteLimit = 40_000

    /// The chat's stored key (`WatchSession.id`).
    let sessionID: String
    /// Oldest first.
    let messages: [WatchChatMessage]
    /// The host is on a turn in this chat; nil when it could not say.
    let isWorking: Bool?
    /// Why the phone could not read the chat, in its words. The messages are then empty, and
    /// say nothing about the chat.
    let failure: String?

    init(sessionID: String, messages: [WatchChatMessage] = [], isWorking: Bool? = nil, failure: String? = nil) {
        self.sessionID = sessionID
        self.messages = Self.newest(messages)
        self.isWorking = isWorking
        self.failure = failure
    }

    /// The newest of `messages` that fit one WatchConnectivity message; the newest always does.
    private static func newest(_ messages: [WatchChatMessage]) -> [WatchChatMessage] {
        var kept: [WatchChatMessage] = []
        var bytes = 0
        for message in messages.suffix(messageLimit).reversed() {
            bytes += message.text.utf8.count
            if bytes > byteLimit, !kept.isEmpty { break }
            kept.append(message)
        }
        return kept.reversed()
    }

    /// JARVIS's last words on one line, for Home's card and the widget. Nil before it said any.
    var lastLine: String? {
        guard let words = messages.last(where: { $0.role == .jarvis })?.text else { return nil }
        let line = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(Self.lineLimit))
    }

    private static let lineLimit = 160
}

extension WatchChat: Codable {
    private enum CodingKeys: String, CodingKey { case sessionID, messages, isWorking = "working", failure }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sessionID: try c.decode(String.self, forKey: .sessionID),
                  messages: try c.decodeIfPresent([WatchChatMessage].self, forKey: .messages) ?? [],
                  isWorking: try c.decodeIfPresent(Bool.self, forKey: .isWorking),
                  failure: try c.decodeIfPresent(String.self, forKey: .failure))
    }
}

/// The wait for JARVIS's answer to something the owner sent from the Watch. The Watch reads the
/// chat every few seconds and hands each reading here. The answer is what JARVIS says after the
/// owner's own message, once the host is done with the turn: what it says on the way there is
/// shown, but is not the answer. Pure, so the phone's tests cover it.
struct WatchAnswerWait: Equatable {
    /// How often the chat is read while the owner waits.
    static let interval: Duration = .seconds(4)
    /// How long the Watch says JARVIS is working before it stops asking that often.
    static let patience: TimeInterval = 120
    /// How far the host's clock and the Watch's may disagree about when the message was sent.
    static let clockSlack: TimeInterval = 120

    enum Phase: Equatable {
        case waiting
        /// The turn is over and JARVIS answered.
        case answered
        /// Too long: the owner is told the answer will be in the chat. One that still comes
        /// while the chat is showing counts.
        case gaveUp
    }

    /// Something JARVIS said since the owner's message.
    struct News: Equatable {
        let message: WatchChatMessage
        /// The owner has not been told of these words yet.
        let isNew: Bool
        /// The turn is over: this is the answer.
        let isAnswer: Bool
    }

    let sessionID: String
    /// What was sent, as it reads in the chat.
    let text: String
    let startedAt: Date
    /// The answer is read aloud when it comes.
    let readsAloud: Bool
    private(set) var phase = Phase.waiting
    /// The messages the chat already held, so an older message with the same words is not taken
    /// for this one.
    private let known: Set<String>
    private var told: String?

    init(sent text: String, sessionID: String, chat: WatchChat?, at startedAt: Date, readsAloud: Bool) {
        self.sessionID = sessionID
        self.text = WatchChatMessage.fitting(text).text
        self.startedAt = startedAt
        self.readsAloud = readsAloud
        known = chat?.sessionID == sessionID ? Set(chat?.messages.map(\.id) ?? []) : []
    }

    /// Takes one reading of the chat, and says what is new in it.
    mutating func read(_ chat: WatchChat, now: Date) -> News? {
        guard phase != .answered, chat.sessionID == sessionID, chat.failure == nil else { return nil }
        guard let sent = index(in: chat),
              let message = chat.messages[(sent + 1)...].last(where: { $0.role == .jarvis }) else {
            missed(now: now)
            return nil
        }
        // The host may store the same reply again under a newer id: the words are what is new.
        let isNew = message.text != told
        told = message.text
        let isAnswer = chat.isWorking != true
        if isAnswer { phase = .answered } else { missed(now: now) }
        return isNew || isAnswer ? News(message: message, isNew: isNew, isAnswer: isAnswer) : nil
    }

    /// A reading that brought no answer, or could not be taken.
    mutating func missed(now: Date) {
        if phase == .waiting, now.timeIntervalSince(startedAt) >= Self.patience { phase = .gaveUp }
    }

    /// The owner's message while the chat does not hold it yet: the host keeps it a moment later.
    func unsaved(in chat: WatchChat?) -> String? {
        guard phase != .answered else { return nil }
        return chat.flatMap(index(in:)) == nil ? text : nil
    }

    private func index(in chat: WatchChat) -> Int? {
        chat.messages.lastIndex { message in
            message.role == .owner && message.text == text && !known.contains(message.id)
                && (message.at ?? startedAt) >= startedAt.addingTimeInterval(-Self.clockSlack)
        }
    }
}
