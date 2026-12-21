import AppIntents
import Foundation

/// The one place the Action button's control opens: the note screen, on the microphone.
enum JarvisWatchTarget: String, AppEnum {
    case note

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "JARVIS screens")
    static let caseDisplayRepresentations: [JarvisWatchTarget: DisplayRepresentation] = [
        .note: DisplayRepresentation(title: "Voice note"),
    ]
}

/// What the Action button runs. The system brings the Watch app to the front to perform it, cold
/// or warm, and the app opens its note screen. The widget extension compiles this file too, as
/// opening the app requires, and has nothing of it to run: `WatchControlOpener` is how the intent
/// reaches the app's model, which the extension does not hold.
struct DictateNoteIntent: OpenIntent {
    static var title: LocalizedStringResource = "Dictate note"

    /// `OpenIntent` requires its target to be a parameter; the one control there is opens the
    /// note, so it is set here and nothing is asked of the owner. The parameter's own
    /// initializer is the one the `@Parameter(title:)` form uses, found by inference.
    @Parameter(title: "Voice note")
    var target: JarvisWatchTarget

    init() {
        _target = .init(title: "Voice note")
        target = .note
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchControlOpener.openNote()
        return .result()
    }
}

/// The intent's one door into the Watch app. The app wires `open` at launch; a tap that arrives
/// first is kept for it, so none is dropped.
@MainActor
enum WatchControlOpener {
    private static var open: (() -> Void)?
    /// A tap that came before the app could take it.
    private static var isHeld = false

    static func wire(_ open: @escaping () -> Void) {
        self.open = open
        if isHeld {
            isHeld = false
            open()
        }
    }

    static func openNote() {
        if let open { open() } else { isHeld = true }
    }
}
