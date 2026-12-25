import XCTest
@testable import HermesMobile

/// The Watch's quick note, from the microphone opening to the phone's word (`WatchNoteFlow`).
/// Pure, so the phone's tests cover the wrist's flow; `WatchModel` only wires it to the recorder
/// and the link.
final class WatchNoteFlowTests: XCTestCase {

    private let nothing = "Nothing was recorded."
    private let start = Date(timeIntervalSince1970: 1_794_500_000)

    private func recording() -> WatchNoteFlow {
        var flow = WatchNoteFlow()
        flow.started(at: start)
        return flow
    }

    private func sending() -> WatchNoteFlow {
        var flow = recording()
        flow.stopped(seconds: 4, bytes: 9_000, nothingRecorded: nothing)
        flow.send()
        return flow
    }

    // MARK: Recording

    func testANoteRecordsThenStopsThenGoesOnceAndIsSent() {
        var flow = WatchNoteFlow()
        XCTAssertEqual(flow.phase, .starting)
        XCTAssertFalse(flow.send(), "Nothing recorded yet: Send has nothing to hand over")

        flow.started(at: start)
        XCTAssertEqual(flow.phase, .recording(since: start))
        XCTAssertTrue(flow.canSend)

        flow.stopped(seconds: 4, bytes: 9_000, nothingRecorded: nothing)
        XCTAssertTrue(flow.send())
        XCTAssertEqual(flow.phase, .sending)
        XCTAssertFalse(flow.send(), "A second tap does not send the clip twice")

        flow.sent()
        XCTAssertEqual(flow.phase, .sent)
        XCTAssertFalse(flow.send())
    }

    func testAMicrophoneThatCannotOpenSaysWhy() {
        var flow = WatchNoteFlow()
        flow.couldNotStart("Recording could not start.")
        XCTAssertEqual(flow.phase, .blocked("Recording could not start."))
        XCTAssertFalse(flow.canSend)
        flow.started(at: start)
        XCTAssertEqual(flow.phase, .blocked("Recording could not start."), "A start that lands late does not hide the reason")
    }

    func testAClipUnderASecondIsDroppedAndAnEmptyOneSaysNothingWasRecorded() {
        var slip = recording()
        slip.stopped(seconds: 0.6, bytes: 900, nothingRecorded: nothing)
        XCTAssertEqual(slip.phase, .tooShort)
        XCTAssertFalse(slip.send())

        var empty = recording()
        empty.stopped(seconds: 5, bytes: 0, nothingRecorded: nothing)
        XCTAssertEqual(empty.phase, .blocked(nothing))
        XCTAssertFalse(empty.send())
    }

    func testARecordingThatEndsByItselfWaitsForSendWithItsClip() {
        // A call took the microphone, or the longest note was reached: the owner still decides.
        var flow = recording()
        flow.stopped(seconds: 12, bytes: 40_000, nothingRecorded: nothing)
        XCTAssertEqual(flow.phase, .stopped(seconds: 12))
        XCTAssertTrue(flow.canSend)
        XCTAssertTrue(flow.send())
    }

    // MARK: What became of it

    func testAPhoneOutOfReachLeavesTheClipQueuedAndItsLaterAnswerStillCounts() {
        var flow = sending()
        flow.queued()
        XCTAssertEqual(flow.phase, .queued)
        XCTAssertTrue(flow.isWithPhone)
        flow.sent()
        XCTAssertEqual(flow.phase, .sent)

        var slow = sending()
        slow.unanswered()
        XCTAssertEqual(slow.phase, .onItsWay, "Not called failed: the phone may still be on it")
        slow.failed("JARVIS could not be reached.", mayRetry: true)
        XCTAssertEqual(slow.phase, .failed("JARVIS could not be reached.", mayRetry: true))
    }

    func testOnlyANoteThatSurelyWentNowhereCanBeSentAgain() {
        var safe = sending()
        safe.failed("JARVIS could not be reached.", mayRetry: true)
        XCTAssertTrue(safe.canSend)
        XCTAssertTrue(safe.send())
        XCTAssertEqual(safe.phase, .sending)

        var unsure = sending()
        unsure.failed("The note could not be sent.", mayRetry: false)
        XCTAssertFalse(unsure.canSend, "It may have reached JARVIS: never said twice")
        XCTAssertFalse(unsure.send())
    }

    // MARK: Asking again

    func testAnAskWhileRecordingKeepsTheRecordingAndAnyOtherAskStartsANewOne() {
        XCTAssertFalse(recording().takesNewNote(screenUp: true), "The Action button pressed twice does not cut the note off")
        XCTAssertTrue(recording().takesNewNote(screenUp: false), "A screen that is gone holds nothing back")
        XCTAssertTrue(sending().takesNewNote(screenUp: true), "The clip is handed over: the next note need not wait for it")
        XCTAssertTrue(WatchNoteFlow().takesNewNote(screenUp: false))
        var blocked = WatchNoteFlow()
        blocked.couldNotStart("Recording could not start.")
        XCTAssertTrue(blocked.takesNewNote(screenUp: true), "Asking again tries the microphone again")
    }
}
