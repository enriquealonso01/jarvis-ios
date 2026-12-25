import AppIntents
import Foundation
import os

/// The places the Action button, Siri and Shortcuts can open.
enum JarvisWatchTarget: String, AppEnum {
    /// The note screen, on the microphone.
    case note
    case ask
    case requests
    case lastReply

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "JARVIS screens")
    static let caseDisplayRepresentations: [JarvisWatchTarget: DisplayRepresentation] = [
        .note: DisplayRepresentation(title: "Voice note"),
        .ask: DisplayRepresentation(title: "Ask JARVIS"),
        .requests: DisplayRepresentation(title: "What's waiting"),
        .lastReply: DisplayRepresentation(title: "Last reply"),
    ]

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

/// What the Action button's controls run, each with its own place. The system brings the Watch app
/// to the front to perform it, cold or warm, and the app opens that screen. The widget extension
/// compiles this file too, as opening the app requires, and has nothing of it to run:
/// `WatchControlOpener` is how the intent reaches the app's model, which the extension does not
/// hold. One intent serves every place because App Intents takes a single `OpenIntent` for each
/// type of target.
struct OpenJarvisIntent: OpenIntent {
    static var title: LocalizedStringResource = "JARVIS screens"

    /// The parameter's own initializer is the one the `@Parameter(title:)` form uses, found by
    /// inference.
    @Parameter(title: "JARVIS screens")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "JARVIS screens")
        target = .note
    }

    init(_ target: JarvisWatchTarget) {
        self.init()
        self.target = target
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // The process is in the line: a control whose intent ran in the widget extension, not
        // the app, says `ext`, and the app never hears of the tap.
        WatchControlOpener.trace("entry control=\(target.rawValue) perform")
        WatchControlOpener.open(target)
        return .result()
    }
}

/// The intents' one door into the Watch app. The app wires `opener` at launch; a tap that arrives
/// first is kept for it, so none is dropped.
@MainActor
enum WatchControlOpener {
    private static var opener: ((JarvisWatchTarget) -> Void)?
    /// A tap that came before the app could take it.
    private static var held: JarvisWatchTarget?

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

    /// Sends the trace's lines to the phone; the app sets it at launch. Nil in the widget
    /// extension, whose lines wait in the App Group for the app's next run.
    static var flusher: (() -> Void)?

    private static let logger = Logger(subsystem: "com.enriquecodes.jarvis.watchkitapp", category: "watchapp")

    /// One line of the Watch's trace, in a few words, never a message's text: to the unified log
    /// (a simulator's `log show`, a sysdiagnose) and on its way to the phone's uploaded log.
    static func trace(_ line: String) {
        let process = (Bundle.main.bundleIdentifier ?? "").hasSuffix(".widgets") ? "ext" : "app"
        let stamped = WatchTraceInbox.stamped(line, at: Date(), process: process)
        logger.notice("\(stamped, privacy: .public)")
        WatchTraceInbox.append(stamped, to: WatchWidgetStatus.sharedDefaults())
        flusher?()
    }
}
