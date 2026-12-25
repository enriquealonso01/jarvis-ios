import SwiftUI
import WidgetKit

/// The Voice note control, for Control Center, the Smart Stack and the Action button: one tap
/// opens JARVIS recording a note for a new chat. Its action is `VoiceNoteControlIntent`, which
/// asks the system for the Watch app in front; the app decides what the tap does, and does
/// nothing while a call holds the wrist.
@available(watchOS 26.0, *)
struct DictateNoteControl: ControlWidget {
    static let kind = "jarvis.watch.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: VoiceNoteControlIntent()) {
                Label("Voice note", systemImage: "mic.fill")
            }
        }
        .displayName("Voice note")
        .description("Record a voice note for JARVIS.")
    }
}
