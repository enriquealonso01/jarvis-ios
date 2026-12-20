import Combine
import XCTest
@testable import HermesMobile

/// Stands in for CallKit and the bridge in a test: remembers the answer it was asked for, and
/// each call the bridge was told ended. The answer is taken at once unless `refuses` is set.
final class WatchCallStandIn {
    private(set) var answers: [UUID] = []
    private(set) var ended: [String] = []
    var refuses = false

    func answer(_ call: UUID, completion: @escaping @Sendable (Error?) -> Void) {
        answers.append(call)
        completion(refuses ? NSError(domain: "WatchCallTests", code: 1,
                                     userInfo: [NSLocalizedDescriptionKey: "CallKit refused"]) : nil)
    }

    func bridgeHeard(_ callID: String) { ended.append(callID) }
}

/// The Watch's hand on the phone's call (`CallManager`): its answer drives the same CallKit
/// action the phone's screen does, with the speaker on; ending, from either side, tells the
/// bridge which call ended; and the mirror names the call, so a Watch still ringing it stops.
@MainActor
final class CallManagerWatchTests: XCTestCase {

    private func makeCalls(_ standIn: WatchCallStandIn) -> CallManager {
        CallManager(requestingStartWith: nil, answeringWith: standIn.answer, notifyingBridgeOfEnd: standIn.bridgeHeard)
    }

    /// A VoIP push from the bridge, as `handleVoIPPayload` reads it.
    private func ring(_ calls: CallManager, id: String) {
        calls.handleVoIPPayload(["reason": "JARVIS call", "call_id": id, "gateway_ws": "/voice-gw"])
    }

    // MARK: The mirror

    func testTheMirrorNamesTheCallWhileItRingsAndAfterItEnds() {
        let calls = makeCalls(WatchCallStandIn())
        defer { calls.endActiveCall() }
        var mirrors: [WatchCallState] = []
        let observing = calls.watchCallUpdates.sink { mirrors.append($0) }
        defer { observing.cancel() }

        ring(calls, id: "c-1")
        XCTAssertEqual(calls.watchCallState, WatchCallState(callID: "c-1", state: "ringing", muted: false, transcript: nil))

        calls.endActiveCall() // declined on the phone, while the Watch may still be ringing
        XCTAssertEqual(mirrors.last, WatchCallState(callID: "c-1", state: "idle", muted: false, transcript: nil),
                       "The Watch acts only on a mirror of the call it rings, so the end must still name it")
    }

    func testAMirrorOfALiveCallCarriesTheTranscriptAndTheMute() {
        let calls = makeCalls(WatchCallStandIn())
        defer { calls.endActiveCall() }
        var mirrors: [WatchCallState] = []
        let observing = calls.watchCallUpdates.sink { mirrors.append($0) }
        defer { observing.cancel() }

        ring(calls, id: "c-2")
        calls.callState = "active"
        calls.lastTranscript = "Hello, sir."
        calls.setMutedFromWatch(callID: "c-2", muted: true)
        XCTAssertEqual(calls.watchCallState, WatchCallState(callID: "c-2", state: "active", muted: true, transcript: "Hello, sir."))

        calls.endActiveCall()
        XCTAssertEqual(mirrors.last?.callID, "c-2")
        XCTAssertEqual(mirrors.last?.state, "idle")
        XCTAssertNil(mirrors.last?.transcript)
    }

    // MARK: What the Watch asks of the call

    func testAnAnswerFromTheWatchTurnsTheSpeakerOnAndLeavesTheBridgeAlone() async {
        let standIn = WatchCallStandIn()
        let calls = makeCalls(standIn)
        defer { calls.endActiveCall() }
        ring(calls, id: "c-1")
        let speakerOn = expectation(description: "speaker on")
        let watching = calls.$isSpeakerOn.dropFirst().filter { $0 }.prefix(1).sink { _ in speakerOn.fulfill() }
        defer { watching.cancel() }

        calls.answerFromWatch(callID: "c-1")
        XCTAssertEqual(standIn.answers, [calls.activeCallUUID].compactMap { $0 },
                       "CallKit takes the answer the phone's own screen drives, so the media path is unchanged")
        await fulfillment(of: [speakerOn], timeout: 5)
        XCTAssertTrue(calls.isSpeakerOn)
        XCTAssertEqual(WebRTCClient.speakerEnabled, true, "The iPhone is now the call's speaker")
        XCTAssertTrue(standIn.ended.isEmpty, "The bridge is not told yet: that would hang up the Watch's own call screen")
        XCTAssertEqual(calls.callState, "ringing", "Connecting is the media path's to say, as before")
    }

    func testAnAnswerCallKitRefusedFailsTheCallAndTellsTheBridge() async {
        let standIn = WatchCallStandIn()
        standIn.refuses = true
        let calls = makeCalls(standIn)
        let failed = expectation(description: "call failed")
        let watching = calls.$callState.filter { $0.hasPrefix("failed") }.prefix(1).sink { _ in failed.fulfill() }
        defer { watching.cancel() }
        ring(calls, id: "c-1")

        calls.answerFromWatch(callID: "c-1")
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(calls.watchCallState.callID, "c-1", "Still the Watch's own call, so its screen closes with the reason")
        XCTAssertTrue(calls.watchCallState.state.hasPrefix("failed: "))
        XCTAssertEqual(standIn.ended, ["c-1"])
        XCTAssertNil(calls.activeCallUUID)
    }

    func testEndFromTheWatchTellsTheBridgeWhichCallEnded() {
        let standIn = WatchCallStandIn()
        let calls = makeCalls(standIn)
        ring(calls, id: "c-1")

        calls.endFromWatch(callID: "c-1")
        XCTAssertEqual(standIn.ended, ["c-1"], "So the bridge stops the Watch's ringing")
        XCTAssertEqual(calls.callState, "idle")
        XCTAssertNil(calls.activeCallUUID)
        XCTAssertEqual(calls.watchCallState.callID, "c-1", "Still named: the Watch may still be ringing it")
    }

    func testAMuteFromTheWatchFollowsTheLiveCall() {
        let standIn = WatchCallStandIn()
        let calls = makeCalls(standIn)
        defer { calls.endActiveCall() }
        ring(calls, id: "c-1")

        calls.setMutedFromWatch(callID: "c-1", muted: true)
        XCTAssertTrue(calls.isMuted, "The same state the phone's screens drive")
        XCTAssertEqual(calls.watchCallState.muted, true)

        calls.setMutedFromWatch(callID: "c-2", muted: false)
        XCTAssertTrue(calls.isMuted, "Another call's mute is not this call's")
        calls.setMutedFromWatch(callID: "c-1", muted: false)
        XCTAssertFalse(calls.isMuted)
    }

    func testTheWatchCannotSteerACallThatIsNotItsOwn() {
        let standIn = WatchCallStandIn()
        let calls = makeCalls(standIn)
        defer { calls.endActiveCall() }
        ring(calls, id: "c-1")

        calls.answerFromWatch(callID: "c-2")
        calls.endFromWatch(callID: "c-2")
        calls.setMutedFromWatch(callID: "c-2", muted: true)
        XCTAssertTrue(standIn.answers.isEmpty)
        XCTAssertTrue(standIn.ended.isEmpty)
        XCTAssertEqual(calls.callState, "ringing")
        XCTAssertFalse(calls.isMuted)
    }

    // MARK: Pushes that come again

    func testARedeliveredPushDoesNotRingAgain() {
        let standIn = WatchCallStandIn()
        let calls = makeCalls(standIn)
        ring(calls, id: "c-1")
        let ringing = calls.activeCallUUID

        ring(calls, id: "c-1") // again, while it rings
        XCTAssertEqual(calls.activeCallUUID, ringing, "The same call is not stacked on itself")
        ring(calls, id: "c-2") // a different call while one is live
        XCTAssertEqual(calls.activeCallUUID, ringing, "One call at a time: the live call is untouched")
        XCTAssertEqual(calls.watchCallID, "c-1")
        XCTAssertEqual(standIn.ended, [])

        calls.endActiveCall()
        XCTAssertEqual(standIn.ended, ["c-1"])
        ring(calls, id: "c-1")
        XCTAssertNil(calls.activeCallUUID, "A push for a call that just ended never rings")
        XCTAssertEqual(calls.callState, "idle")
        ring(calls, id: "c-2")
        XCTAssertNil(calls.activeCallUUID, "Nor does the one it bumped")
        XCTAssertEqual(standIn.ended, ["c-1"])
    }

    // MARK: Registration

    func testRegistrationCarriesTheWatchTokenNextToThePhones() {
        let body = CallManager.registrationBody(deviceToken: "a1", watchToken: "b2", bundleID: "com.x")
        XCTAssertEqual(body["device_token"] as? String, "a1")
        XCTAssertEqual(body["bundle_id"] as? String, "com.x")
        XCTAssertEqual(body["watch_token"] as? String, "b2")

        XCTAssertNil(CallManager.registrationBody(deviceToken: "a1", watchToken: nil, bundleID: "com.x")["watch_token"],
                     "No Watch leaves the bridge's memory alone")
        XCTAssertEqual(CallManager.registrationBody(deviceToken: "a1", watchToken: "", bundleID: "com.x")["watch_token"] as? String, "",
                       "An empty token clears it")
    }
}
