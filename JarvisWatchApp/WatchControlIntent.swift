import AppIntents
import Foundation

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

/// What the Action button runs. The system brings the Watch app to the front to perform it, cold
/// or warm, and the app opens its note screen. The widget extension compiles this file too, as
/// opening the app requires, and has nothing of it to run: `WatchControlOpener` is how the intent
/// reaches the app's model, which the extension does not hold.
struct DictateNoteIntent: OpenIntent {
    static var title: LocalizedStringResource = "Dictate note"

    /// `OpenIntent` requires its target to be a parameter; each intent here has its own place, so
    /// it is set here and nothing is asked of the owner. The parameter's own initializer is the
    /// one the `@Parameter(title:)` form uses, found by inference.
    @Parameter(title: "Voice note")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "Voice note")
        target = .note
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.open(target)
        return .result()
    }
}

/// Opens the microphone; the words go to the marked chat and the answer is read aloud.
struct AskJarvisIntent: OpenIntent {
    static var title: LocalizedStringResource = "Ask JARVIS"

    @Parameter(title: "Ask JARVIS")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "Ask JARVIS")
        target = .ask
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.open(target)
        return .result()
    }
}

/// Opens the requests waiting for the owner.
struct OpenRequestsIntent: OpenIntent {
    static var title: LocalizedStringResource = "What's waiting"

    @Parameter(title: "What's waiting")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "What's waiting")
        target = .requests
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.open(target)
        return .result()
    }
}

/// Opens the marked chat at its newest message.
struct LastReplyIntent: OpenIntent {
    static var title: LocalizedStringResource = "Last reply"

    @Parameter(title: "Last reply")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "Last reply")
        target = .lastReply
    }

    @MainActor
    func perform() async throws -> some IntentResult {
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
        if let opener { opener(target) } else { held = target }
    }
}
