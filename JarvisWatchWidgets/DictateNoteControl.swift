import SwiftUI
import WidgetKit

/// The Action button's control: one tap opens JARVIS on the microphone, straight into a note.
/// The system brings the app to the front and runs `OpenJarvisIntent` there; the Watch app
/// decides what the tap does, and does nothing while a call holds the wrist.
@available(watchOS 26.0, *)
struct DictateNoteControl: ControlWidget {
    static let kind = "jarvis.watch.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenJarvisIntent(.note)) {
                Label("Voice note", systemImage: "mic.fill")
            }
        }
        .displayName("Voice note")
        .description("Dictate a note to JARVIS.")
    }
}
