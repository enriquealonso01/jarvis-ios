import AppIntents
import Foundation

/// The Watch's App Shortcuts: what Siri answers to, and what the Action button and the Shortcuts
/// app list under JARVIS. The app's alone: its widget extension offers the same places as
/// controls (`JarvisControls`).
struct WatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskJarvisIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Talk to \(.applicationName)"
            ],
            shortTitle: "Ask JARVIS",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: DictateNoteIntent(),
            phrases: [
                "Voice note in \(.applicationName)",
                "New \(.applicationName) voice note"
            ],
            shortTitle: "Voice note",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: OpenRequestsIntent(),
            phrases: [
                "Open requests in \(.applicationName)",
                "Show \(.applicationName) requests"
            ],
            shortTitle: "What's waiting",
            systemImageName: "tray.full.fill"
        )
        AppShortcut(
            intent: LastReplyIntent(),
            phrases: [
                "Last reply from \(.applicationName)",
                "Open the last \(.applicationName) reply"
            ],
            shortTitle: "Last reply",
            systemImageName: "text.bubble.fill"
        )
        AppShortcut(
            intent: SayWhatsWaitingIntent(),
            phrases: [
                "What's waiting in \(.applicationName)",
                "Is anything waiting in \(.applicationName)"
            ],
            shortTitle: "Say what's waiting",
            systemImageName: "speaker.wave.2.fill"
        )
    }
}

/// Says how many requests wait without opening the app: the count the Watch app last wrote for
/// its widget.
struct SayWhatsWaitingIntent: AppIntent {
    static var title: LocalizedStringResource = "Say what's waiting"
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let count = WatchWidgetStatus.load(from: WatchWidgetStatus.sharedDefaults()).requests
        let line: String
        switch count {
        case 0: line = String(localized: "Nothing is waiting.")
        case 1: line = String(localized: "One request is waiting.")
        default: line = String(localized: "\(count) requests are waiting.")
        }
        return .result(dialog: IntentDialog(stringLiteral: line))
    }
}
