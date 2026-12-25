import AppIntents
import Foundation

/// The Watch's App Shortcuts: what Siri answers to and what the Shortcuts list shows under
/// JARVIS. The app's alone: its widget extension offers the same places as controls
/// (`JarvisControls`). On the owner's Watch (watchOS 27.0) the Action button's Shortcut list
/// shows none of these, cause not looked into: there the controls are the Action button's way in.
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
            intent: OpenLastReplyIntent(),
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

/// Records for a new chat, which then opens on the Watch with the answer read aloud.
struct AskJarvisIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask JARVIS"
    /// watchOS 11 to 25 read this; from watchOS 26 Apple documents `supportedModes` instead.
    static var openAppWhenRun = true
    /// The app comes to the front before `perform()` runs, as Apple documents for watchOS 26.
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Written before anything else: an intent that never reaches the app is seen by its absence.
        WatchControlOpener.trace("entry intent=AskJarvis perform")
        WatchControlOpener.open(.ask)
        return .result()
    }
}

/// Records a note for a new chat. The type keeps its first name, which the owner's own shortcuts
/// hold on to.
struct DictateNoteIntent: AppIntent {
    static var title: LocalizedStringResource = "Voice note"
    /// watchOS 11 to 25 read this; from watchOS 26 Apple documents `supportedModes` instead.
    static var openAppWhenRun = true
    /// The app comes to the front before `perform()` runs, as Apple documents for watchOS 26.
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Written before anything else: an intent that never reaches the app is seen by its absence.
        WatchControlOpener.trace("entry intent=DictateNote perform")
        WatchControlOpener.open(.note)
        return .result()
    }
}

/// Opens the requests waiting for the owner.
struct OpenRequestsIntent: AppIntent {
    static var title: LocalizedStringResource = "What's waiting"
    /// watchOS 11 to 25 read this; from watchOS 26 Apple documents `supportedModes` instead.
    static var openAppWhenRun = true
    /// The app comes to the front before `perform()` runs, as Apple documents for watchOS 26.
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Written before anything else: an intent that never reaches the app is seen by its absence.
        WatchControlOpener.trace("entry intent=OpenRequests perform")
        WatchControlOpener.open(.requests)
        return .result()
    }
}

/// Opens the marked chat at its newest message.
struct OpenLastReplyIntent: AppIntent {
    static var title: LocalizedStringResource = "Last reply"
    /// watchOS 11 to 25 read this; from watchOS 26 Apple documents `supportedModes` instead.
    static var openAppWhenRun = true
    /// The app comes to the front before `perform()` runs, as Apple documents for watchOS 26.
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Written before anything else: an intent that never reaches the app is seen by its absence.
        WatchControlOpener.trace("entry intent=OpenLastReply perform")
        WatchControlOpener.open(.lastReply)
        return .result()
    }
}

/// Says how many requests wait without opening the app: the count the Watch app last wrote for
/// its widget.
struct SayWhatsWaitingIntent: AppIntent {
    static var title: LocalizedStringResource = "Say what's waiting"
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        WatchControlOpener.trace("entry intent=SayWhatsWaiting perform")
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
