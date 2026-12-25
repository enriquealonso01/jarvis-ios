import Foundation

/// Where a voice note on the Watch's note screen is, from the first tap to its last word.
enum WatchNotePhase: Equatable, Sendable {
    /// Asking for the microphone, or waiting for it to open.
    case starting
    /// The microphone is open. `since` is what the elapsed time counts from.
    case recording(since: Date)
    /// The recording ended by itself (a call took the microphone, or the longest note was
    /// reached): the clip is whole, and Send is still the owner's to tap.
    case stopped(seconds: TimeInterval)
    /// Nothing was recorded, and why, in one line.
    case blocked(String)
    /// Under a second: a slip of the finger, not a note. Dropped, and said.
    case tooShort
    /// The clip is with the system on its way to a phone in reach, whose answer is awaited.
    case sending
    /// The phone is out of reach: the system holds the clip, and delivers it when it is back.
    case queued
    /// In reach, but no answer yet: the phone finishes it without this screen.
    case onItsWay
    /// The phone said the server took it.
    case sent
    /// The phone's reason, or why the clip never reached it. `mayRetry` when the note surely
    /// went nowhere, so sending the same clip again cannot say it twice.
    case failed(String, mayRetry: Bool)
}

/// The note screen's state: one recorded clip, and what became of it. Pure, so the phone's tests
/// cover the Watch's flow; `WatchModel` wires it to the recorder and the link.
struct WatchNoteFlow: Equatable, Sendable {
    /// A clip shorter than this is a slip, as on the phone (`QuickVoiceController.minimumDuration`).
    static let minimumDuration: TimeInterval = 1

    /// The clip's id, whether it is Ask JARVIS, and the chat it answers. With no chat it opens a
    /// new one.
    let clip: WatchClip
    private(set) var phase: WatchNotePhase = .starting

    init(clip: WatchClip = WatchClip()) { self.clip = clip }

    /// A recording is starting, running, or waiting for Send: a new one would lose it.
    var isCapturing: Bool {
        switch phase {
        case .starting, .recording, .stopped: return true
        default: return false
        }
    }

    /// The clip was handed over, and what the phone says about it is still news here.
    var isWithPhone: Bool {
        switch phase {
        case .sending, .queued, .onItsWay: return true
        default: return false
        }
    }

    /// Whether Send does anything now.
    var canSend: Bool {
        switch phase {
        case .recording, .stopped, .failed(_, mayRetry: true): return true
        default: return false
        }
    }

    /// Whether another ask for the note screen (the mic button, the Action button, a widget's tap)
    /// starts a new recording. Not over one still being made on the screen that is up: it is what
    /// was asked for. A clip already handed over needs no screen, so a new note can always follow.
    func takesNewNote(screenUp: Bool) -> Bool { !(screenUp && isCapturing) }

    mutating func started(at date: Date) {
        if phase == .starting { phase = .recording(since: date) }
    }

    mutating func couldNotStart(_ reason: String) {
        if phase == .starting { phase = .blocked(reason) }
    }

    /// The recorder stopped, on Send or by itself. A clip too short to be a note, or an empty one,
    /// goes no further.
    mutating func stopped(seconds: TimeInterval, bytes: Int, nothingRecorded: String) {
        guard case .recording = phase else { return }
        if bytes <= 0 { phase = .blocked(nothingRecorded) }
        else if seconds < Self.minimumDuration { phase = .tooShort }
        else { phase = .stopped(seconds: seconds) }
    }

    /// Hands the stopped clip over, or the same clip again after a failure that allows it. False
    /// when there is nothing to send, or it is already on its way: a second tap sends nothing.
    @discardableResult
    mutating func send() -> Bool {
        switch phase {
        case .stopped, .failed(_, mayRetry: true):
            phase = .sending
            return true
        default: return false
        }
    }

    mutating func queued() { if phase == .sending { phase = .queued } }

    mutating func unanswered() { if phase == .sending { phase = .onItsWay } }

    mutating func sent() { if isWithPhone { phase = .sent } }

    mutating func failed(_ reason: String, mayRetry: Bool) {
        if isWithPhone { phase = .failed(reason, mayRetry: mayRetry) }
    }
}
