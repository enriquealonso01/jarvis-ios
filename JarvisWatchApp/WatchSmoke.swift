#if DEBUG
import Foundation

/// The simulator's proof of the ways in, for the `watch-smoke` CI mode: launched with
/// `-jarvisSmoke <steps>`, the app seeds what a phone would have sent and then runs exactly the
/// code a real way in runs. Debug builds only: none of this is in a TestFlight build.
///
/// Steps, comma separated:
/// - `chat`: a snapshot with two chats and one request (the first chat gets marked); `nochat`:
///   no snapshot at all, and no chat marked, as on a Watch the phone never reached.
/// - `messages`: the marked chat holds a few messages. `held`: two quick replies wait for the
///   iPhone, one of them refused.
/// - `onCall`: the iPhone is on a JARVIS call the Watch follows. `staleCall`: it was, and the
///   phone then said it has no call (as a phone that restarted says).
/// - `open=<note|ask|requests|lastReply>`: an intent's or a control's tap, run before the app's
///   door is wired, as on a cold launch: `WatchControlOpener.open`, what their `perform()` calls.
/// - `kept=<note|ask|requests|lastReply>`: a control's tap whose intent the system ran in the
///   widget extension: the place waits in the App Group, as `WatchControlOpener.arrive` leaves it
///   there, and the app opens it when it comes to the front.
/// - `tap=<mic|ask|chat|reply>`: Home's and the chat's buttons, a moment after launch: the calls
///   those buttons make.
/// - `fakemic`: a recorder that hears nothing and writes a stand-in clip, for a simulator without
///   a microphone. `brokenmic`: one that cannot start. Without either, the real recorder.
/// - `send`: three seconds after the tap, the note screen's Send.
/// - `answer=<sent|failed>`: the phone is taken to be in reach, and two seconds after Send it
///   says this. No phone is there: only what the Watch does with the answer is shown.
/// - `linkup`: five seconds after Send, the link to the phone comes up.
/// - `stay`: how a send went stays on screen, for a screenshot.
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
        if steps.contains("fakemic") { model.makeRecorder = { StandInRecorder(starts: true) } }
        if steps.contains("brokenmic") { model.makeRecorder = { StandInRecorder(starts: false) } }
        if steps.contains("stay") { model.smokeHoldsResults = true }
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
            model.smokeReceive(.chat(WatchChat(sessionID: id, messages: [
                WatchChatMessage(id: "m1", role: .owner, text: "Find me flights to Lisbon in March", at: now.addingTimeInterval(-600)),
                WatchChatMessage(id: "m2", role: .jarvis, text: "Three nonstop options. The 9:40 on the 12th is the cheapest at $412.", at: now.addingTimeInterval(-540)),
                WatchChatMessage(id: "m3", role: .owner, text: "Book the 9:40", at: now.addingTimeInterval(-120)),
                WatchChatMessage(id: "m4", role: .jarvis, text: "Booked. Confirmation is in your email.", at: now.addingTimeInterval(-60)),
            ])))
        }
        if steps.contains("held") { model.smokeHoldReplies() }
        if steps.contains("onCall") || steps.contains("staleCall") {
            WatchCallCenter.shared.mirror(WatchCallState(callID: "smoke-call", state: "active", muted: false, transcript: nil))
        }
        if steps.contains("staleCall") {
            WatchCallCenter.shared.mirror(.idle)
            WatchTrace.log("smoke: after the phone's idle the Watch holds \(WatchCallCenter.shared.tracked == nil ? "no call" : "a call")")
        }
        if let name = value("kept") {
            WatchPendingEntry.hold(name, at: Date(), in: WatchWidgetStatus.sharedDefaults())
            WatchTrace.log("smoke: \(name) kept in the App Group, as the extension leaves it")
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

    /// After launch: a button, then Send, then the phone's answer.
    static func afterLaunch(_ model: WatchModel) {
        let tap = value("tap")
        let sends = steps.contains("send")
        let answer = value("answer")
        guard tap != nil || sends else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            switch tap {
            case "mic": model.tapMic()
            case "ask": model.tapMic(asking: true)
            case "chat": model.openChat()
            case "reply":
                model.openChat()
                try? await Task.sleep(for: .seconds(1))
                model.tapReply()
            default: break
            }
            guard sends else { return }
            try? await Task.sleep(for: .seconds(3))
            if answer != nil { model.smokePhoneInReach() }
            model.sendNote()
            if steps.contains("linkup") {
                try? await Task.sleep(for: .seconds(5))
                model.smokeLinkUp()
            }
            guard let answer else { return }
            try? await Task.sleep(for: .seconds(2))
            let clip = model.noteFlow.clip
            let words = "Remind me to call the bank tomorrow"
            let chat = clip.session ?? WatchSession(id: "smoke-new", profile: "default", title: words, preview: words)
            model.smokeReceive(.clipResult(WatchClipResult(
                id: clip.id, outcome: answer == "sent" ? .sent : .failed("The recording could not be transcribed."),
                session: answer == "sent" ? chat : nil, transcript: answer == "sent" ? words : "",
                isAsk: clip.isAsk, mayRetry: answer != "sent")))
        }
    }
}

/// A recorder with no microphone behind it.
@MainActor
private final class StandInRecorder: WatchNoteRecording {
    var onEnded: (() -> Void)?
    private let starts: Bool
    private var startedAt = Date()

    init(starts: Bool) { self.starts = starts }

    func requestPermission() async -> Bool { true }

    func start(writingTo url: URL) throws {
        guard starts else { throw WatchRecorderError.refused }
        try Data(repeating: 0x4A, count: 4_096).write(to: url)
        startedAt = Date()
    }

    func stop() -> TimeInterval { Date().timeIntervalSince(startedAt) }
}
#endif
