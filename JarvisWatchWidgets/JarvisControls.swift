import SwiftUI
import WidgetKit

/// The other places the Action button and Control Center can open, each as `DictateNoteControl`
/// is: the system brings the app to the front and the intent opens its screen there.

/// Ask out loud, and hear the answer.
@available(watchOS 26.0, *)
struct AskJarvisControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "jarvis.watch.ask") {
            ControlWidgetButton(action: OpenJarvisIntent(.ask)) {
                Label("Ask JARVIS", systemImage: "waveform")
            }
        }
        .displayName("Ask JARVIS")
        .description("Ask out loud and hear the answer.")
    }
}

/// The requests waiting for the owner.
@available(watchOS 26.0, *)
struct RequestsControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "jarvis.watch.requests") {
            ControlWidgetButton(action: OpenJarvisIntent(.requests)) {
                Label("What's waiting", systemImage: "tray.full.fill")
            }
        }
        .displayName("What's waiting")
        .description("Open the requests waiting for you.")
    }
}

/// The marked chat, at its newest message.
@available(watchOS 26.0, *)
struct LastReplyControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "jarvis.watch.lastReply") {
            ControlWidgetButton(action: OpenJarvisIntent(.lastReply)) {
                Label("Last reply", systemImage: "text.bubble.fill")
            }
        }
        .displayName("Last reply")
        .description("Open your marked chat at its newest message.")
    }
}
