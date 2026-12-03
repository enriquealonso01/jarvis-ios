import Foundation

/// Where a JARVIS session began, which is what the Sessions list filters by: a chat started in
/// the app, a voice call (texting after the call continues in that same session), a Signal
/// thread, or anything else (a hand-off JARVIS opened in a specialist, a Bot Chat fed by a
/// scheduled job, the terminal, another messaging platform).
///
/// The host stores it as the session's `source`. The app and the voice broker both write
/// `hermex` today, so a call is told by the title the broker gives it; a broker that writes its
/// own source (`voice`) is read too. A call renamed after the list saw it stays a call
/// (`JarvisCallSessionMemory`).
enum SessionOrigin: String, CaseIterable, Hashable, Identifiable, Sendable {
    case app
    case call
    case signal
    case other

    var id: String { rawValue }

    /// The title the voice broker gives a call's session: "Voice call · Dec 01, 16:24".
    static let callTitlePrefix = "Voice call · "
    /// Sources a voice broker may write for a call's session.
    static let callSources: Set<String> = ["voice", "call", "voice-call", "voice_call"]
    /// The source of a session the app, or a client speaking as it, created.
    static let appSource = "hermex"

    /// The origin of a row with the host's `source` and `title`. A row without a source (a new
    /// chat's placeholder, an older host) is the app's own. `knownCall` is true for a session
    /// the list has already seen titled as a call.
    static func classify(source: String?, title: String?, knownCall: Bool = false) -> SessionOrigin {
        let source = (source ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if knownCall || callSources.contains(source) { return .call }
        switch source {
        case "signal":
            return .signal
        case appSource, "":
            return isCallTitle(title) ? .call : .app
        default:
            return .other
        }
    }

    static func isCallTitle(_ title: String?) -> Bool {
        title?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(callTitlePrefix) == true
    }

    /// The filter's name.
    var title: String {
        switch self {
        case .app: String(localized: "App")
        case .call: String(localized: "Calls")
        case .signal: String(localized: "Signal")
        case .other: String(localized: "Others")
        }
    }

    var systemImage: String {
        switch self {
        case .app: "iphone"
        case .call: "phone.fill"
        case .signal: "message.fill"
        case .other: "tray.full"
        }
    }

    /// What a row of this origin is called on a list that mixes origins (a search), and for
    /// VoiceOver. Nil for the app's own chats, which need no mark.
    var rowLabel: String? {
        switch self {
        case .app: nil
        case .call: String(localized: "Call")
        case .signal: String(localized: "Signal")
        case .other: String(localized: "Automation")
        }
    }

    /// The empty list's line under this filter.
    var emptyTitle: String {
        switch self {
        case .app: String(localized: "No chats started in the app yet")
        case .call: String(localized: "No calls yet")
        case .signal: String(localized: "No Signal threads")
        case .other: String(localized: "Nothing else here")
        }
    }

    var emptyDescription: String {
        switch self {
        case .app: String(localized: "New Session starts one. Calls, Signal threads and what JARVIS opens on its own are under the other filters.")
        case .call: String(localized: "A call's chat shows here, so you can keep texting in it after you hang up.")
        case .signal: String(localized: "Threads from your Signal groups and direct messages show here.")
        case .other: String(localized: "Hand-offs, scheduled jobs' chats and terminal sessions show here.")
        }
    }
}

/// The sessions the list has seen titled as a call, by lineage root, so a call keeps its origin
/// after it is renamed. Kept per server in `UserDefaults`, newest last, and capped.
struct JarvisCallSessionMemory {
    static let limit = 400

    private let defaults: UserDefaults
    private let key: String
    private(set) var roots: [String]
    private var known: Set<String>

    init(server: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "jarvis.sessions.calls|\(server.absoluteString)"
        roots = defaults.stringArray(forKey: key) ?? []
        known = Set(roots)
    }

    func contains(_ root: String) -> Bool { known.contains(root) }

    /// Remembers each of `rows` the host titles as a call. Writes only when one is new.
    mutating func note(_ rows: [SessionSummary]) {
        var added = false
        for row in rows {
            guard let root = row.hermes?.lineageRoot, !known.contains(root),
                  SessionOrigin.classify(source: row.hermes?.source, title: row.title) == .call else { continue }
            known.insert(root)
            roots.append(root)
            added = true
        }
        guard added else { return }
        if roots.count > Self.limit {
            roots.removeFirst(roots.count - Self.limit)
            known = Set(roots)
        }
        defaults.set(roots, forKey: key)
    }
}

/// One section of the Sessions list: the rows that are busy now, the pinned ones, then the rest
/// by the day of their last activity.
struct SessionListGroup: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case active, pinned, today, yesterday, week, earlier
    }

    let kind: Kind
    let sessions: [SessionSummary]

    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .active: String(localized: "Active now")
        case .pinned: String(localized: "Pinned")
        case .today: String(localized: "Today")
        case .yesterday: String(localized: "Yesterday")
        case .week: String(localized: "Previous 7 Days")
        case .earlier: String(localized: "Earlier")
        }
    }

    /// Splits `sessions`, already in the list's order (latest activity first), into sections,
    /// each row in exactly one. A row `isActive` (a reply running, a question waiting, agents
    /// working in the background) leads the list whatever its day or pin. Empty sections are
    /// left out, and the order inside each is the order given.
    static func groups(
        _ sessions: [SessionSummary],
        isActive: (SessionSummary) -> Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [SessionListGroup] {
        var buckets: [Kind: [SessionSummary]] = [:]
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
        for session in sessions {
            let kind: Kind
            if isActive(session) {
                kind = .active
            } else if session.pinned == true {
                kind = .pinned
            } else if let time = session.lastMessageAt ?? session.updatedAt ?? session.createdAt, time > 0 {
                let date = Date(timeIntervalSince1970: time)
                if date >= startOfToday {
                    kind = .today
                } else if date >= startOfYesterday {
                    kind = .yesterday
                } else if date >= startOfWeek {
                    kind = .week
                } else {
                    kind = .earlier
                }
            } else {
                kind = .earlier
            }
            buckets[kind, default: []].append(session)
        }
        return Kind.allCases.compactMap { kind in
            buckets[kind].map { SessionListGroup(kind: kind, sessions: $0) }
        }
    }
}

/// What the origin filter shows on each of its chips: how many loaded rows it holds, and
/// whether one of them is busy or unread, so a filter that is not selected still says it has
/// something to look at.
struct SessionOriginSummary: Equatable {
    var count = 0
    var needsAttention = false

    /// The summary of each origin over `sessions`.
    static func summaries(
        _ sessions: [SessionSummary],
        origin: (SessionSummary) -> SessionOrigin,
        needsAttention: (SessionSummary) -> Bool
    ) -> [SessionOrigin: SessionOriginSummary] {
        var result: [SessionOrigin: SessionOriginSummary] = [:]
        for session in sessions {
            let key = origin(session)
            var summary = result[key] ?? SessionOriginSummary()
            summary.count += 1
            if !summary.needsAttention, needsAttention(session) { summary.needsAttention = true }
            result[key] = summary
        }
        return result
    }
}

extension SessionRowAttentionState {
    /// How many agents each session has working in the background, by the session that owns
    /// them, from one `delegation.status` reply's `active` list. A finished or failed record
    /// the host has yet to drop is not counted.
    static func hermesBackgroundWork(_ items: [BotJSON]) -> [String: Int] {
        var work: [String: Int] = [:]
        for item in items {
            guard let owner = item["owner_agent_session_id"].text, !owner.isEmpty else { continue }
            if let status = item["status"].text?.lowercased(),
               ["completed", "complete", "done", "failed", "error", "cancelled", "canceled", "interrupted", "timeout"]
                .contains(status) { continue }
            work[owner, default: 0] += 1
        }
        return work
    }
}
