import SwiftUI
import WidgetKit

/// The other places Control Center, the Smart Stack and the Action button can open, each as
/// `DictateNoteControl` is: a plain intent of its own that asks for the app in front
/// (`WatchControlIntent.swift`), and the app opens its screen.

/// Ask out loud, and hear the answer.
@available(watchOS 26.0, *)
struct AskJarvisControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "jarvis.watch.ask") {
            ControlWidgetButton(action: AskJarvisControlIntent()) {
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
            ControlWidgetButton(action: RequestsControlIntent()) {
                Label("What's waiting", systemImage: "tray.full.fill")
            }
        }
        .displayName("What's waiting")
        .description("Open the requests waiting for you.")
    }
}

/// The marked chat, at its newest message. Its intent is an `OpenIntent`, the other documented
/// way for a control to open its app, until a real Watch has shown which one it takes.
@available(watchOS 26.0, *)
struct LastReplyControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "jarvis.watch.lastReply") {
            ControlWidgetButton(action: LastReplyControlIntent()) {
                Label("Last reply", systemImage: "text.bubble.fill")
            }
        }
        .displayName("Last reply")
        .description("Open your marked chat at its newest message.")
    }
}
