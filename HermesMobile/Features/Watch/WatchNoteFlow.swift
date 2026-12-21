import Foundation

/// How the note screen's dictation is started. The screen asks when it opens; the ask is answered
/// by the first try that has an interface controller to present from. On a cold launch (the
/// Action button, a widget's tap) the SwiftUI root has none yet, so a try without one counts and
/// the next turn of the main run loop tries again. Once the tries run out the loop rests until
/// something kicks it (the screen appearing), and the field is there for typing either way: the
/// tap is never dropped.
struct WatchDictationRequest: Equatable {
    /// Tries without an interface controller before the loop rests: one every 50 ms, so a cold
    /// launch gets two seconds to put its root up.
    static let turnLimit = 40

    private(set) var isPending = false
    private(set) var turns = 0

    /// The screen wants dictation.
    mutating func ask() {
        isPending = true
        turns = 0
    }

    /// Whether to present now. Presenting ends the request; a try with no controller to present
    /// from spends a try.
    mutating func takeTurn(hasController: Bool) -> Bool {
        guard isPending else { return false }
        guard hasController else {
            turns += 1
            return false
        }
        isPending = false
        turns = 0
        return true
    }

    /// The request still stands and the tries have not run out.
    var shouldKeepTrying: Bool { isPending && turns < Self.turnLimit }
}

/// Where a note on its confirm screen is.
enum WatchNotePhase: Equatable, Sendable {
    /// The words are on screen to be changed, and Send is live.
    case editing
    /// With the phone, waiting for its word. Send does nothing here: there is no dead tap.
    case sending
    /// The phone said the server took it. The screen closes on its own.
    case sent
    /// The iPhone was out of reach: the note waits in the outbox, and the screen closes.
    case kept
}

/// The note screen's state: the words, what became of a send, and where the screen is. Pure, so
/// the phone's tests cover the Watch's flow.
struct WatchNoteFlow: Equatable {
    private(set) var phase: WatchNotePhase = .editing
    /// The words as dictated or typed.
    var draft = ""
    /// Why the phone did not send the note, in its words. Shown with the note, which stays.
    private(set) var failure: String?

    var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether Send can go now.
    var canSend: Bool { phase == .editing && !trimmed.isEmpty }

    /// Starts a send. False for nothing to send, or for one already on its way.
    @discardableResult
    mutating func send() -> Bool {
        guard canSend else { return false }
        phase = .sending
        failure = nil
        return true
    }

    mutating func sent() { phase = .sent }

    mutating func kept() { phase = .kept }

    /// The phone refused it, or could not: the words stay to be changed and sent again.
    mutating func refused(_ reason: String) {
        failure = reason
        phase = .editing
    }

    /// The system dictation's words. Nothing dictated closes the screen with no draft.
    mutating func dictated(_ words: String?) -> Bool {
        guard let words = words?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty else { return false }
        draft = words
        return true
    }

    /// A waiting note taken back to be changed, sent again or dropped.
    mutating func takeBack(_ transcript: String, refusal: String?) {
        draft = transcript
        failure = refusal
        phase = .editing
    }
}

/// What a tap on the Action button does. A JARVIS call holds the wrist, whether ringing, taken
/// here or followed from the phone, and nothing is dictated over it.
enum WatchControlAction: Equatable, Sendable {
    case dictate
    case nothing

    /// `onCall`: the Watch holds a call, ringing or live.
    static func forTap(onCall: Bool) -> WatchControlAction { onCall ? .nothing : .dictate }
}
