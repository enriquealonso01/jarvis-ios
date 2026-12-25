import Foundation

/// What the Watch's Smart Stack widget shows: how many requests wait for the owner, how many
/// notes wait for the iPhone, and JARVIS's last line in the marked chat for when neither does. The Watch app writes it into the App Group's defaults it shares
/// with its widget extension and tells WidgetKit to reload; the extension reads it. Foundation
/// only, so the iPhone app and `JarvisWatchApp` compile it and the phone's tests cover it.
struct WatchWidgetStatus: Equatable, Sendable {
    static let requestsKey = "watch.widget.requests"
    static let notesKey = "watch.widget.notes"
    static let chatKey = "watch.widget.chat"
    static let lineKey = "watch.widget.line"
    /// The Info.plist key naming the App Group the Watch app shares with its widget extension.
    static let groupKey = "WatchAppGroupIdentifier"

    var requests = 0
    var notesWaiting = 0
    /// The marked chat's title.
    var chatTitle = ""
    /// The last thing JARVIS said there, on one line; empty when the Watch has not read any.
    var lastLine = ""

    /// Nothing waits anywhere.
    var isEmpty: Bool { requests == 0 && notesWaiting == 0 }

    /// How much waits, for the round widget.
    var waiting: Int { requests + notesWaiting }

    /// What the wide widget shows.
    enum Face: Equatable, Sendable {
        case counts
        case lastLine
        /// Nothing waits, and nothing was read yet.
        case calm
    }

    var face: Face {
        if !isEmpty { return .counts }
        return lastLine.isEmpty ? .calm : .lastLine
    }

    /// What the Watch app holds. `requests` are its pending requests, `notes` its outbox.
    init(requests: Int = 0, notesWaiting: Int = 0, chatTitle: String = "", lastLine: String = "") {
        self.requests = requests
        self.notesWaiting = notesWaiting
        self.chatTitle = chatTitle
        self.lastLine = lastLine
    }

    /// Where a tap takes the Watch app: the requests when some wait (a widget has one tap), else
    /// the quick note, which records at once, when notes wait for the iPhone; else the
    /// chat whose last line it shows, or home without one.
    var destination: WatchDeepLink {
        if requests > 0 { return .requests }
        if notesWaiting > 0 { return .note }
        return face == .lastLine ? .chat : .home
    }

    /// The round widget is a count while requests wait, else JARVIS's microphone.
    var circularDestination: WatchDeepLink { requests > 0 ? .requests : .note }

    func save(to defaults: UserDefaults) {
        defaults.set(requests, forKey: Self.requestsKey)
        defaults.set(notesWaiting, forKey: Self.notesKey)
        defaults.set(chatTitle, forKey: Self.chatKey)
        defaults.set(lastLine, forKey: Self.lineKey)
    }

    static func load(from defaults: UserDefaults) -> WatchWidgetStatus {
        WatchWidgetStatus(requests: defaults.integer(forKey: requestsKey), notesWaiting: defaults.integer(forKey: notesKey),
                          chatTitle: defaults.string(forKey: chatKey) ?? "", lastLine: defaults.string(forKey: lineKey) ?? "")
    }

    /// The defaults the Watch app and its widget extension share. Without the App Group's
    /// entitlement a build gets a suite of its own: the widget then reads zeros, and stays calm.
    static func sharedDefaults() -> UserDefaults {
        let group = Bundle.main.object(forInfoDictionaryKey: groupKey) as? String
        return group.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }
}

/// Where the Watch app can be opened straight to: through the `jarvis-watch://` scheme its widget
/// uses (`widgetURL`), and from the Action button and Siri (`JarvisWatchTarget`).
enum WatchDeepLink: Hashable, Sendable {
    case home
    case requests
    /// The quick note, which records at once.
    case note
    /// Ask JARVIS: the same recording, and the answer read aloud.
    case ask
    /// The marked chat, at its newest message.
    case chat

    static let scheme = "jarvis-watch"

    /// The link's host, which is what the app reads.
    private var name: String {
        switch self {
        case .home: return "home"
        case .requests: return "requests"
        case .note: return "note"
        case .ask: return "ask"
        case .chat: return "chat"
        }
    }

    var url: URL {
        // A scheme and a constant host: this cannot fail to parse.
        return URL(string: "\(Self.scheme)://\(name)") ?? URL(string: "\(Self.scheme)://home")!
    }

    /// The link a URL names, or nil for another scheme or an unknown place (which opens nothing).
    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        switch url.host?.lowercased() {
        case "home", nil, "": self = .home
        case "requests": self = .requests
        case "note": self = .note
        case "ask": self = .ask
        case "chat": self = .chat
        default: return nil
        }
    }

    /// The place a tap from outside the screens opens (the Smart Stack widget's, the Action
    /// button's), or nil while a JARVIS call holds the wrist, ringing or live.
    /// Nothing opens under a call, and the tap is not kept for after it: kept, it would open
    /// the microphone by itself minutes later, when the call ended and the note screen showed.
    func opening(onCall: Bool) -> WatchDeepLink? { onCall ? nil : self }
}

/// What a way in does: the Action button, Siri, a control, the widget's tap, or one of Home's
/// buttons. One rule for all of them, and none ends in nothing: what cannot open says why on
/// Home. Pure, so the phone's tests cover the Watch's.
enum WatchEntry: Equatable, Sendable {
    case home
    case requests
    /// The note screen, recording, whether or not a chat is marked: the note opens a new one.
    case note
    /// Ask JARVIS: the note screen, whose new chat then opens on the Watch.
    case ask
    case chat
    /// There is no chat to open yet: Home, with a line that says so.
    case noChatToOpen
    /// A JARVIS call holds the wrist: nothing opens under it and the tap is not kept (kept, it
    /// would open the microphone by itself when the call ended); Home says so.
    case heldByCall
}

extension WatchDeepLink {
    /// What this way in does now. `hasChat`: a chat is marked; `onCall`: a JARVIS call is
    /// ringing or live on the Watch.
    func entry(hasChat: Bool, onCall: Bool) -> WatchEntry {
        if onCall { return .heldByCall }
        switch self {
        case .home: return .home
        case .requests: return .requests
        case .note: return .note
        case .ask: return .ask
        case .chat: return hasChat ? .chat : .noChatToOpen
        }
    }
}

/// A way in that ran outside the Watch app: a control's intent the system ran in the widget
/// extension, which can open nothing. Its place waits here, in the App Group's defaults, for the
/// app, and only briefly: kept longer it would open the microphone by itself the next time the
/// app is opened for something else. Foundation only.
enum WatchPendingEntry {
    static let targetKey = "watch.entry.pending.target"
    static let dateKey = "watch.entry.pending.at"
    /// How long a kept place is still what the owner meant.
    static let life: TimeInterval = 20

    static func hold(_ target: String, at date: Date, in defaults: UserDefaults) {
        defaults.set(target, forKey: targetKey)
        defaults.set(date.timeIntervalSince1970, forKey: dateKey)
    }

    /// The kept place, which leaves either way; nil when none waits or it waited too long.
    static func take(from defaults: UserDefaults, now: Date) -> String? {
        guard let target = defaults.string(forKey: targetKey) else { return nil }
        let age = now.timeIntervalSince1970 - defaults.double(forKey: dateKey)
        defaults.removeObject(forKey: targetKey)
        defaults.removeObject(forKey: dateKey)
        return (0...life).contains(age) ? target : nil
    }
}

/// The Watch's trace lines on their way to the phone, kept in the App Group's defaults so a line
/// written by the widget extension's process (a control's intent run there) reaches the phone
/// the next time the app runs. Oldest first, at most `limit`. Foundation only.
enum WatchTraceInbox {
    static let key = "watch.trace.pending"
    static let limit = 200
    /// Longest line kept; the phone cuts again on its side.
    static let lineLimit = 180

    static func append(_ line: String, to defaults: UserDefaults) {
        var lines = defaults.stringArray(forKey: key) ?? []
        lines.append(String(line.prefix(lineLimit)))
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
        defaults.set(lines, forKey: key)
    }

    /// Everything waiting, which leaves the inbox.
    static func drain(_ defaults: UserDefaults) -> [String] {
        let lines = defaults.stringArray(forKey: key) ?? []
        if !lines.isEmpty { defaults.removeObject(forKey: key) }
        return lines
    }

    /// The line as the phone keeps it: the Watch's own time (a queued line arrives later), and
    /// which process wrote it, the app or the widget extension.
    static func stamped(_ line: String, at date: Date, process: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return "\(formatter.string(from: date)) \(process): \(line)"
    }
}
