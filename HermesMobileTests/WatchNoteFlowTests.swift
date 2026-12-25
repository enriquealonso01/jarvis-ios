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

    // MARK: Notes on the Watch's disk

    private func makeShelf() throws -> WatchClipShelf {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return WatchClipShelf(directory: folder)
    }

    private func record(_ id: String, after seconds: TimeInterval = 0, on shelf: WatchClipShelf) throws -> WatchClip {
        try Data("clip".utf8).write(to: shelf.audioURL(id))
        return WatchClip(id: id, recordedAt: start.addingTimeInterval(seconds), isAsk: true)
    }

    func testANoteSentBeforeTheLinkIsUpWaitsThroughARelaunchAndGoesOnce() throws {
        let first = try makeShelf()
        let late = try record("c-2", after: 60, on: first), early = try record("c-1", on: first)
        XCTAssertTrue(first.keep(late))
        XCTAssertTrue(first.keep(early))
        XCTAssertEqual(first.handOver { _, _ in false }.map(\.isTaken), [false, false])

        // The app was closed; its next launch finds both, whole.
        let relaunched = WatchClipShelf(directory: first.directory)
        XCTAssertEqual(relaunched.waiting, [early, late], "Oldest first, and still an Ask")
        var taken: [String] = []
        _ = relaunched.handOver { clip, file in
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            taken.append(clip.id)
            return true
        }
        XCTAssertEqual(taken, ["c-1", "c-2"])
        XCTAssertTrue(relaunched.waiting.isEmpty)
        XCTAssertTrue(relaunched.handOver { _, _ in true }.isEmpty, "What the system took is not handed over again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: relaunched.audioURL("c-1").path), "The audio stays until the phone answers")
        relaunched.remove("c-1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: relaunched.audioURL("c-1").path))
    }

    func testATransferTheSystemGaveUpOnWaitsAgain() throws {
        let shelf = try makeShelf()
        let clip = try record("c-1", on: shelf)
        XCTAssertTrue(shelf.keep(clip))
        _ = shelf.handOver { _, _ in true }
        XCTAssertTrue(shelf.keep(clip))
        XCTAssertEqual(shelf.waiting, [clip])
    }

    func testOldAudioGoesButANoteStillWaitingNeverDoes() throws {
        let shelf = try makeShelf()
        let waiting = try record("c-1", on: shelf)
        XCTAssertTrue(shelf.keep(waiting))
        _ = try record("c-2", on: shelf)
        shelf.clearOld(now: Date())
        XCTAssertTrue(FileManager.default.fileExists(atPath: shelf.audioURL("c-2").path), "Its answer may still come")
        shelf.clearOld(now: Date().addingTimeInterval(WatchClipShelf.keptFor + 60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shelf.audioURL("c-2").path))
        XCTAssertEqual(shelf.waiting, [waiting])
    }
}
