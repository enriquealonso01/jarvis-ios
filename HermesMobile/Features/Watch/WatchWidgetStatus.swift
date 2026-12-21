import Foundation

/// What the Watch's Smart Stack widget shows: how many requests wait for the owner, and how many
/// notes wait for the iPhone. The Watch app writes it into the App Group's defaults it shares
/// with its widget extension and tells WidgetKit to reload; the extension reads it. Foundation
/// only, so the iPhone app and `JarvisWatchApp` compile it and the phone's tests cover it.
struct WatchWidgetStatus: Equatable, Sendable {
    static let requestsKey = "watch.widget.requests"
    static let notesKey = "watch.widget.notes"
    /// The Info.plist key naming the App Group the Watch app shares with its widget extension.
    static let groupKey = "WatchAppGroupIdentifier"

    var requests = 0
    var notesWaiting = 0

    /// Nothing waits anywhere: the widget is a calm placeholder.
    var isEmpty: Bool { requests == 0 && notesWaiting == 0 }

    /// What the Watch app holds. `requests` are its pending requests, `notes` its outbox.
    init(requests: Int = 0, notesWaiting: Int = 0) {
        self.requests = requests
        self.notesWaiting = notesWaiting
    }

    /// Where a tap takes the Watch app: the requests when some wait (a widget has one tap), else
    /// the quick note, which opens on the microphone, when notes wait for the iPhone; home when
    /// nothing does.
    var destination: WatchDeepLink {
        if requests > 0 { return .requests }
        return notesWaiting > 0 ? .note : .home
    }

    func save(to defaults: UserDefaults) {
        defaults.set(requests, forKey: Self.requestsKey)
        defaults.set(notesWaiting, forKey: Self.notesKey)
    }

    static func load(from defaults: UserDefaults) -> WatchWidgetStatus {
        WatchWidgetStatus(requests: defaults.integer(forKey: requestsKey), notesWaiting: defaults.integer(forKey: notesKey))
    }

    /// The defaults the Watch app and its widget extension share. Without the App Group's
    /// entitlement a build gets a suite of its own: the widget then reads zeros, and stays calm.
    static func sharedDefaults() -> UserDefaults {
        let group = Bundle.main.object(forInfoDictionaryKey: groupKey) as? String
        return group.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }
}

/// Where the Watch app can be opened straight to, through the `jarvis-watch://` scheme its
/// widget uses (`widgetURL`).
enum WatchDeepLink: Hashable, Sendable {
    case home
    case requests
    /// The quick note, which opens on the microphone.
    case note

    static let scheme = "jarvis-watch"

    /// The link's host, which is what the app reads.
    private var name: String {
        switch self {
        case .home: return "home"
        case .requests: return "requests"
        case .note: return "note"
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
        default: return nil
        }
    }

    /// The place a tap from outside the screens opens (the Smart Stack widget's), or nil while a
    /// JARVIS call holds the wrist, ringing or live: the Action button's rule (`WatchControlAction`).
    /// Nothing opens under a call, and the tap is not kept for after it: kept, it would open
    /// dictation by itself minutes later, when the call ended and the note screen it wrote showed.
    func opening(onCall: Bool) -> WatchDeepLink? { onCall ? nil : self }
}
