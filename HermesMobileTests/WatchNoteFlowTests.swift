import XCTest
@testable import HermesMobile

/// The Watch's note screen, from its first tap to its last (`WatchNoteFlow`): the dictation it
/// opens on, what the screen says as a send goes, and what the Action button does. Pure, so the
/// phone's tests cover the wrist's flow; `WatchModel` only wires it to WatchKit and the phone.
final class WatchNoteFlowTests: XCTestCase {

    // MARK: Opening on the microphone

    func testAColdLaunchTriesAgainUntilThereIsAnInterfaceControllerAndThenPresentsOnce() {
        var request = WatchDictationRequest()
        XCTAssertFalse(request.takeTurn(hasController: true), "Nothing asked for: nothing is presented")

        request.ask()
        XCTAssertTrue(request.isPending)
        // The Action button launched the app: the root view is not up, so there is nothing to
        // present from yet. Each turn without one spends a try and keeps the request standing.
        for _ in 0..<3 {
            XCTAssertFalse(request.takeTurn(hasController: false))
            XCTAssertTrue(request.isPending)
        }
        XCTAssertTrue(request.shouldKeepTrying)
        XCTAssertTrue(request.takeTurn(hasController: true), "The first turn with a controller presents")
        XCTAssertFalse(request.isPending)
        XCTAssertFalse(request.takeTurn(hasController: true), "Presented once: the next turn does not present again")
    }

    func testTheTriesRunOutAndRestUntilTheScreenAsksAgain() {
        var request = WatchDictationRequest()
        request.ask()
        for _ in 0..<WatchDictationRequest.turnLimit {
            XCTAssertTrue(request.shouldKeepTrying)
            XCTAssertFalse(request.takeTurn(hasController: false))
        }
        XCTAssertFalse(request.shouldKeepTrying, "The loop rests: the field is there for typing")
        XCTAssertTrue(request.isPending, "But the tap is still not dropped")
        // The screen appears again (a look at the wrist, a return from the background): it asks anew.
        request.ask()
        XCTAssertEqual(request.turns, 0)
        XCTAssertTrue(request.shouldKeepTrying)
        XCTAssertTrue(request.takeTurn(hasController: true))
    }

    // MARK: The confirm screen

    func testWordsDictatedThenSentGoThroughSendingToSentAndSendDoesNothingTwice() {
        var flow = WatchNoteFlow()
        XCTAssertEqual(flow.phase, .editing)
        XCTAssertFalse(flow.canSend, "Nothing to send yet")
        XCTAssertFalse(flow.send())

        XCTAssertTrue(flow.dictated("  ship it  "), "Words are on screen")
        XCTAssertEqual(flow.draft, "ship it")
        XCTAssertTrue(flow.canSend)
        XCTAssertTrue(flow.send())
        XCTAssertEqual(flow.phase, .sending, "With the phone, waiting for its word")
        XCTAssertFalse(flow.send(), "No dead tap: a second Send does nothing while one is on its way")
        XCTAssertFalse(flow.canSend)

        flow.sent()
        XCTAssertEqual(flow.phase, .sent)
    }

    func testNothingDictatedOrAnEmptyDictationLeavesNoDraftToCloseOn() {
        var flow = WatchNoteFlow()
        XCTAssertFalse(flow.dictated(nil), "The system dictation's own cancel")
        XCTAssertEqual(flow.draft, "")
        XCTAssertFalse(flow.dictated("   "), "A mic that heard nothing")
        XCTAssertEqual(flow.draft, "")
        XCTAssertFalse(flow.canSend)
    }

    func testARefusalKeepsTheWordsWithTheReasonAndSendLive() {
        var flow = WatchNoteFlow()
        flow.dictated("ship it")
        flow.send()
        flow.refused("JARVIS could not be reached.")
        XCTAssertEqual(flow.phase, .editing, "The words stay, to be changed and sent again")
        XCTAssertEqual(flow.draft, "ship it")
        XCTAssertEqual(flow.failure, "JARVIS could not be reached.")
        XCTAssertTrue(flow.canSend, "Send is live again")
        XCTAssertTrue(flow.send())
        XCTAssertNil(flow.failure, "A new send clears the old reason")
        XCTAssertEqual(flow.phase, .sending)
    }

    func testAPhoneOutOfReachKeepsTheNoteForLater() {
        var flow = WatchNoteFlow()
        flow.dictated("ship it")
        flow.send()
        flow.kept()
        XCTAssertEqual(flow.phase, .kept, "The note is in the outbox; the screen closes on its own")
        XCTAssertFalse(flow.canSend)
    }

    func testAHeldNoteTakenBackShowsItsWordsAndWhyItWaited() {
        var flow = WatchNoteFlow()
        flow.takeBack("ship it", refusal: "JARVIS could not be reached.")
        XCTAssertEqual(flow.phase, .editing)
        XCTAssertEqual(flow.draft, "ship it")
        XCTAssertEqual(flow.failure, "JARVIS could not be reached.")
        XCTAssertTrue(flow.canSend)

        flow.takeBack("later", refusal: nil)
        XCTAssertNil(flow.failure, "A note that simply waited has no reason to show")
        XCTAssertEqual(flow.draft, "later")
    }

    // MARK: The Action button

    func testTheActionButtonDictatesUnlessACallHoldsTheWrist() {
        XCTAssertEqual(WatchControlAction.forTap(onCall: false), .dictate)
        XCTAssertEqual(WatchControlAction.forTap(onCall: true), .nothing,
                       "Ringing, taken here or followed from the phone: nothing is dictated over a call")
    }

    // MARK: Asking again while the screen is up

    func testARequestWhileTheNoteScreenIsAlreadyUpIsANewOneForTheScreenToHear() {
        var request = WatchDictationRequest()
        let first = request.ask()
        XCTAssertTrue(request.takeTurn(hasController: true))
        request.answered() // The words came back; the screen stays up with them in its box

        // The Action button, or the widget, now. The screen does not appear again, and a new
        // note resets its words to the same empty draft: nothing about the screen changes but
        // the ask's number, so that is what tells it.
        let again = request.ask()
        XCTAssertNotEqual(again, first)
        XCTAssertTrue(request.isPending, "The request stands, for the screen told by that number to present")
        XCTAssertEqual(request.turns, 0)
        XCTAssertTrue(request.takeTurn(hasController: true))
    }

    func testARequestWhileDictationIsAlreadyOpenRestartsNothing() {
        var request = WatchDictationRequest()
        XCTAssertNotNil(request.ask())
        XCTAssertTrue(request.takeTurn(hasController: true))

        // The Action button while the microphone is up: the request is answered already, and a
        // new dictation would cut off the words being spoken.
        XCTAssertNil(request.ask())
        XCTAssertFalse(request.isPending)

        // The system's words close it, and the screen may be asked again.
        request.answered()
        XCTAssertNotNil(request.ask())
        XCTAssertTrue(request.isPending)
    }
}
