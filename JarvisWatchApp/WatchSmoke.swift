#if DEBUG
import Foundation

/// The simulator's proof of the ways in, for the `watch-smoke` CI mode: launched with
/// `-jarvisSmoke <steps>`, the app seeds what a phone would have sent and then runs exactly the
/// code a real way in runs. Debug builds only: none of this is in a TestFlight build.
///
/// Steps, comma separated:
/// - `chat`: a snapshot with two chats and one request (the first chat gets marked); `nochat`:
///   no snapshot at all, and no chat marked, as on a Watch the phone never reached.
/// - `messages`: the marked chat holds a few messages.
/// - `onCall`: the iPhone is on a JARVIS call the Watch follows. `staleCall`: it was, and the
///   phone then said it has no call (as a phone that restarted says).
/// - `open=<note|ask|requests|lastReply>`: an intent's or a control's tap, run before the app's
///   door is wired, as on a cold launch: `WatchControlOpener.open`, what their `perform()` calls.
/// - `tap=<mic|ask|chat>`: Home's buttons, a moment after launch: the calls those buttons make.
/// - `say`: a few seconds later, words arrive as the note screen's Speak button gives them.
/// - `nodictate`: the automatic dictation is not presented, so a screenshot shows the note
///   screen itself and not the system input over it.
@MainActor
enum WatchSmoke {
    static let argument = "-jarvisSmoke"

    static var steps: [String] {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else { return [] }
        return arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func value(_ key: String) -> String? {
        steps.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
    }

    static let chats = [
        WatchSession(id: "smoke-1", profile: "default", title: "Plan the trip", preview: "Book the flights for March"),
        WatchSession(id: "smoke-2", profile: "default", title: "Groceries", preview: "Milk, eggs"),
    ]

    /// Before the door is wired: the state, then an outside tap.
    static func prepare(_ model: WatchModel) {
        let steps = steps
        guard !steps.isEmpty else { return }
        WatchTrace.log("smoke: \(steps.joined(separator: ","))")
        if steps.contains("nochat") { model.select(nil, quietly: true) }
        if steps.contains("chat") {
            let request = WatchRequest(id: "box:smoke", kind: .approval, title: "Free product for @jamie", detail: "Blocked since Nov 10",
                                       subject: "krendora · jamie", session: "Krendora",
                                       choices: [.init(id: "deny", label: "Deny"), .init(id: "approve", label: "Approve")],
                                       footer: nil, createdAt: Date(), deadline: nil)
            model.apply(WatchSnapshot(signedIn: true, sessions: chats, requests: [request], call: .idle))
        }
        if steps.contains("messages"), let id = model.selectedSessionID {
            let now = Date()
            model.smokeTake(WatchChat(sessionID: id, messages: [
                WatchChatMessage(id: "m1", role: .owner, text: "Find me flights to Lisbon in March", at: now.addingTimeInterval(-600)),
                WatchChatMessage(id: "m2", role: .jarvis, text: "Three nonstop options. The 9:40 on the 12th is the cheapest at $412.", at: now.addingTimeInterval(-540)),
                WatchChatMessage(id: "m3", role: .owner, text: "Book the 9:40", at: now.addingTimeInterval(-120)),
                WatchChatMessage(id: "m4", role: .jarvis, text: "Booked. Confirmation is in your email.", at: now.addingTimeInterval(-60)),
            ]))
        }
        if steps.contains("onCall") || steps.contains("staleCall") {
            WatchCallCenter.shared.mirror(WatchCallState(callID: "smoke-call", state: "active", muted: false, transcript: nil))
        }
        if steps.contains("staleCall") {
            WatchCallCenter.shared.mirror(.idle)
            WatchTrace.log("smoke: after the phone's idle the Watch holds \(WatchCallCenter.shared.tracked == nil ? "no call" : "a call")")
        }
        if let name = value("open") {
            guard let target = JarvisWatchTarget(rawValue: name) else {
                WatchTrace.log("smoke: unknown target \(name)")
                return
            }
            WatchControlOpener.trace("entry intent=smoke:\(name) perform")
            WatchControlOpener.open(target)
        }
    }

    /// After launch: Home's buttons, and words for the note screen.
    static func afterLaunch(_ model: WatchModel) {
        let tap = value("tap")
        let says = steps.contains("say")
        guard tap != nil || says else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            switch tap {
            case "mic": model.tapMic()
            case "ask": model.tapMic(asking: true)
            case "chat": model.openChat()
            default: break
            }
            guard says else { return }
            try? await Task.sleep(for: .seconds(3))
            model.spoke("Remind me to call the bank")
        }
    }
}
#endif
