import Foundation

/// How the note screen's dictation is started. The screen asks when it opens, and again each
/// time a note is asked for while it is already up (the Action button, a widget's tap), which it
/// is told of by the ask's number; the ask is answered by the first try that has an interface
/// controller to present from. On a cold launch (the Action button, a widget's tap) the SwiftUI
/// root has none yet, so a try without one counts and the next turn of the main run loop tries
/// again. Once the tries run out the loop rests until something kicks it (the screen appearing),
/// and the field is there for typing either way: the tap is never dropped.
struct WatchDictationRequest: Equatable {
    /// Tries without an interface controller before the loop rests: one every 50 ms, so a cold
    /// launch gets two seconds to put its root up.
    static let turnLimit = 40

    private(set) var isPending = false
    private(set) var turns = 0
    /// How many times dictation was asked for. The note screen is told a new ask by this: a
    /// request that comes while the screen already shows does not make it appear again, and
    /// nothing else about the screen changes, so its appearance cannot be what tells it.
    private(set) var asks = 0
    /// Presented, and waiting for the system's words.
    private(set) var isPresenting = false

    /// The screen wants dictation. The number of the ask, for the screen to be told by; nil
    /// when the microphone is already open for the last one: that request is answered, and a
    /// new dictation would cut off the words being spoken.
    @discardableResult
    mutating func ask() -> Int? {
        guard !isPresenting else { return nil }
        isPending = true
        turns = 0
        asks += 1
        return asks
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
        isPresenting = true
        return true
    }

    /// The request still stands and the tries have not run out.
    var shouldKeepTrying: Bool { isPending && turns < Self.turnLimit }

    /// The system gave its words, or none: the microphone is closed, and the screen may be
    /// asked again.
    mutating func answered() {
        isPresenting = false
    }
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

    /// Whether Send can go now. With no chat marked there is nowhere for the note to go, so a
    /// poll snapshot that arrived while composing does not leave a Send that does nothing.
    var canSend: Bool { phase == .editing && !trimmed.isEmpty && hasChat }

    /// False while no chat is marked for the note to go to.
    var hasChat = true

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

/// What a tap that asks for the note screen does. The mic button, the Action button and a widget's
/// tap all come through one rule, so none of them decides from something the owner cannot see:
/// whether the note screen is the one showing. Pure, so the phone's tests cover the Watch's.
enum WatchNoteRequest: Equatable, Sendable {
    /// No chat is marked: a note has nowhere to go.
    case nowhere
    /// Nothing changes, and nothing is asked for: the microphone is already open, or the note on
    /// screen is with the phone and its answer is what the screen is for.
    case nothing
    /// The note screen comes back as it was, and dictates nothing. A back swipe took it while its
    /// note was with the phone, or before the phone's refusal came: the note is still the owner's,
    /// and a new one over it would lose it.
    case showAgain
    /// A new note, and the number of its ask for dictation.
    case dictate(ask: Int)

    /// `screenUp`: the note screen is the one showing, the last of the stack. Asked without it, a
    /// note with the phone whose screen was swiped away could never be asked for again: the mic
    /// button, the Action button and the widget would all do nothing until the app was killed.
    static func resolve(hasChat: Bool, note: WatchNoteFlow, screenUp: Bool,
                        dictation: inout WatchDictationRequest) -> WatchNoteRequest {
        guard hasChat else { return .nowhere }
        if note.phase == .sending { return screenUp ? .nothing : .showAgain }
        // A refusal that landed after the screen was taken waits with its words, as a held one does.
        if note.failure != nil, !screenUp { return .showAgain }
        guard let ask = dictation.ask() else { return .nothing }
        return .dictate(ask: ask)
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
