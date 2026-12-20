import Foundation

/// The Watch's one list of requests, newest first, with what became of each answer sent from
/// the wrist. The phone reads the list (`PhoneWatchLink`); this keeps it between reads so an
/// answer's fate survives a snapshot the phone wrote before that answer landed. Foundation only,
/// so the iPhone app and `JarvisWatchApp` can both compile it.
struct WatchRequestsStore: Equatable {
    /// What happened to the owner's answer.
    enum Fate: Codable, Equatable, Sendable {
        /// On its way to the phone.
        case sending
        /// It could not leave: the iPhone is not in reach. Nothing is sent later; the owner
        /// answers on the phone, or again here.
        case held(String)
        /// The phone or the server refused it, or no verdict came back. The request stays, with
        /// the sentence.
        case refused(String)
    }

    private(set) var requests: [WatchRequest] = []
    private(set) var fates: [String: Fate] = [:]
    /// The requests answered for good. A snapshot written before that answer still lists them;
    /// this keeps them from coming back.
    private var answered: [String] = []
    /// How many answered ids are remembered.
    static let memory = 200

    init() {}

    // MARK: Reading

    /// The list as the phone last read it: newest first, without what was answered here.
    mutating func apply(_ incoming: [WatchRequest]) {
        requests = Self.newestFirst(incoming).filter { !answered.contains($0.id) }
        let present = Set(requests.map(\.id))
        fates = fates.filter { present.contains($0.key) }
    }

    /// The requests in `incoming` this Watch has neither shown nor answered, newest first.
    func arrivals(in incoming: [WatchRequest]) -> [WatchRequest] {
        let known = Set(requests.map(\.id)).union(answered)
        return Self.newestFirst(incoming).filter { !known.contains($0.id) }
    }

    static func newestFirst(_ items: [WatchRequest]) -> [WatchRequest] {
        items.sorted { a, b in
            let left = a.createdAt ?? .distantPast, right = b.createdAt ?? .distantPast
            return left == right ? a.id > b.id : left > right
        }
    }

    // MARK: Answering

    mutating func markSending(_ id: String) { fates[id] = .sending }

    mutating func hold(_ id: String, note: String) { fates[id] = .held(note) }

    /// The phone's verdict on an answer. A settled request leaves; a refused one stays with the
    /// sentence, and is never offered as new again either way.
    mutating func settle(_ id: String, with outcome: WatchAnswerOutcome) {
        switch outcome {
        case .sent, .resolvedElsewhere:
            requests.removeAll { $0.id == id }
            fates[id] = nil
            rememberAnswered(id)
        case .failed(let reason), .uncertain(let reason):
            fates[id] = .refused(reason)
        }
    }

    private mutating func rememberAnswered(_ id: String) {
        answered.append(id)
        if answered.count > Self.memory { answered.removeFirst(answered.count - Self.memory) }
    }

    // MARK: Keeping it between launches

    static func load(from url: URL) -> WatchRequestsStore? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WatchRequestsStore.self, from: data)
    }

    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

extension WatchRequestsStore: Codable {
    private enum CodingKeys: String, CodingKey { case requests, fates, answered }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Tolerant: an older file, or one a newer build wrote, still gives what it can.
        requests = (try? c.decode([WatchRequest].self, forKey: .requests)) ?? []
        fates = (try? c.decode([String: Fate].self, forKey: .fates)) ?? [:]
        answered = (try? c.decode([String].self, forKey: .answered)) ?? []
        requests = Self.newestFirst(requests).filter { !answered.contains($0.id) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requests, forKey: .requests)
        try c.encode(fates, forKey: .fates)
        try c.encode(answered, forKey: .answered)
    }
}
