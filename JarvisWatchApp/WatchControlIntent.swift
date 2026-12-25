import AppIntents
import Foundation
import os

/// The places the Action button, Siri, Shortcuts and the controls can open.
enum JarvisWatchTarget: String, Sendable {
    /// The note screen, recording.
    case note
    case ask
    case requests
    case lastReply

    /// The same place as a widget's tap names it, so every way in follows one rule.
    var link: WatchDeepLink {
        switch self {
        case .note: return .note
        case .ask: return .ask
        case .requests: return .requests
        case .lastReply: return .chat
        }
    }
}

// MARK: The controls' actions
//
// Build 129's controls all ran one `OpenIntent` (`OpenJarvisIntent`), built as Apple documents
// for a control that opens its app: compiled by the app and the widget extension, and its
// metadata in both said `openAppWhenRun` and foreground, the same as the shortcuts' intents
// (`ci/watch_smoke.sh` prints it). On the owner's Watch (watchOS 27.0) Control Center still
// answered a tap with "Voice Note failed": the app never came forward and `perform()` ran in
// neither process, while the Voice note shortcut, run from the Shortcuts list, reached the app
// and recorded. (Not from the Action button: on that Watch the Action button's Shortcut list
// shows no app shortcuts at all, cause not looked into, so a control is also the only way to
// put Voice note on the Action button.)
// All that set the control's intent apart from those was the system's open-entity protocol and
// its `target` parameter. Why watchOS fails that is not known from here.
//
// So Voice note, Ask JARVIS and What's waiting each have a plain intent with no parameter: the
// shape of the shortcuts' intents (`WatchShortcuts`) that do reach the app on that Watch. Last
// reply keeps an `OpenIntent`, cleaner than build 129's, so that one build shows on a real
// Watch which shape a control may use. A simulator cannot tap a placed control: what ran, and
// in which process, is in the Watch's trace (`entry control=… perform`, `app:` or `ext:`).

/// Records a note for a new chat.
@available(watchOS 26.0, *)
struct VoiceNoteControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Voice note"
    /// Siri and Shortcuts have `DictateNoteIntent`.
    static var isDiscoverable: Bool = false
    /// The app comes to the front before `perform()` runs.
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.arrive(.note, by: "control")
        return .result()
    }
}

/// Records for a new chat, which then opens on the Watch with the answer read aloud.
@available(watchOS 26.0, *)
struct AskJarvisControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask JARVIS"
    /// Siri and Shortcuts have `AskJarvisIntent`.
    static var isDiscoverable: Bool = false
    /// The app comes to the front before `perform()` runs.
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.arrive(.ask, by: "control")
        return .result()
    }
}

/// Opens the requests waiting for the owner.
@available(watchOS 26.0, *)
struct RequestsControlIntent: AppIntent {
    static var title: LocalizedStringResource = "What's waiting"
    /// Siri and Shortcuts have `OpenRequestsIntent`.
    static var isDiscoverable: Bool = false
    /// The app comes to the front before `perform()` runs.
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.arrive(.requests, by: "control")
        return .result()
    }
}

/// Opens the marked chat at its newest message. Built the other way on purpose: an `OpenIntent`,
/// which is what Apple documents for a control that opens its app, here without build 129's
/// hand-made parameter initializer and with a target type of its own. The three controls above
/// are plain intents. Whichever of the two shapes opens the app on a real Watch is the one all
/// four keep; the trace says which ran (`entry control(open)=…` against `entry control=…`).
@available(watchOS 26.0, *)
struct LastReplyControlIntent: OpenIntent {
    static var title: LocalizedStringResource = "Last reply"
    /// Siri and Shortcuts have `OpenLastReplyIntent`.
    static var isDiscoverable: Bool = false

    @Parameter(title: "Last reply")
    var target: JarvisLastReplyScreen

    init() {
        target = .lastReply
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.arrive(.lastReply, by: "control(open)")
        return .result()
    }
}

/// What `LastReplyControlIntent` opens: only the marked chat. App Intents takes a single
/// `OpenIntent` for each type of target, so this one has its own.
@available(watchOS 26.0, *)
enum JarvisLastReplyScreen: String, AppEnum {
    case lastReply

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Last reply")
    static let caseDisplayRepresentations: [JarvisLastReplyScreen: DisplayRepresentation] = [
        .lastReply: DisplayRepresentation(title: "Last reply"),
    ]
}

/// The intents' one door into the Watch app. The app wires `opener` at launch; a tap that arrives
/// first is kept for it, so none is dropped.
@MainActor
enum WatchControlOpener {
    private static var opener: ((JarvisWatchTarget) -> Void)?
    /// A tap that came before the app could take it.
    private static var held: JarvisWatchTarget?

    /// Whether this process is the Watch app. The other one that compiles this file is its
    /// widget extension, which can open nothing.
    static var isApp: Bool { !(Bundle.main.bundleIdentifier ?? "").hasSuffix(".widgets") }

    static func wire(_ opener: @escaping (JarvisWatchTarget) -> Void) {
        self.opener = opener
        if let held {
            self.held = nil
            opener(held)
        }
    }

    static func open(_ target: JarvisWatchTarget) {
        if let opener { opener(target) } else {
            held = target
            trace("entry \(target.rawValue) held until the app is up")
        }
    }

    /// What a control's `perform()` calls, in whichever process the system ran it. In the app the
    /// screen opens. In the widget extension the place is left in the App Group for the app,
    /// which opens it if it comes to the front in the next moments (`WatchPendingEntry`).
    static func arrive(_ target: JarvisWatchTarget, by source: String) {
        trace("entry \(source)=\(target.rawValue) perform")
        guard !isApp else { return open(target) }
        WatchPendingEntry.hold(target.rawValue, at: Date(), in: WatchWidgetStatus.sharedDefaults())
        trace("entry \(source)=\(target.rawValue) ran in the extension: kept for the app")
    }

    /// The place a control left for the app from the widget extension, while it is still fresh.
    /// It leaves the App Group either way.
    static func takeKept() -> JarvisWatchTarget? {
        WatchPendingEntry.take(from: WatchWidgetStatus.sharedDefaults(), now: Date())
            .flatMap(JarvisWatchTarget.init(rawValue:))
    }

    /// Sends the trace's lines to the phone; the app sets it at launch. Nil in the widget
    /// extension, whose lines wait in the App Group for the app's next run.
    static var flusher: (() -> Void)?

    private static let logger = Logger(subsystem: "com.enriquecodes.jarvis.watchkitapp", category: "watchapp")

    /// One line of the Watch's trace, in a few words, never a message's text: to the unified log
    /// (a simulator's `log show`, a sysdiagnose) and on its way to the phone's uploaded log.
    static func trace(_ line: String) {
        let stamped = WatchTraceInbox.stamped(line, at: Date(), process: isApp ? "app" : "ext")
        logger.notice("\(stamped, privacy: .public)")
        WatchTraceInbox.append(stamped, to: WatchWidgetStatus.sharedDefaults())
        flusher?()
    }
}
