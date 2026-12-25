import XCTest
@testable import HermesMobile

/// What the iPhone and the Apple Watch say to each other over WatchConnectivity (`WatchWire`).
/// The two apps ship separately, so each message's keys are a contract: a Watch on an older
/// phone, or the reverse, must still read what the other wrote and drop what it does not know.
/// Foundation only, so the pure parts the Watch rings and keeps notes by are covered here too.
final class WatchWireTests: XCTestCase {

    private static let date = Date(timeIntervalSince1970: 1_794_500_000)
    private let session = WatchSession(id: "tip", profile: "default", title: "Plan", preview: "ship it")
    private let live = WatchCallState(callID: "c-1", state: "active · speaking", muted: true, transcript: "Hello, sir.")
    private let request = WatchRequest(
        id: WatchRequestID.runtime(sessionID: "s-7", requestID: "r-1"), kind: .command, title: "rm -rf build",
        detail: "Deletes the build folder", subject: "terminal", session: "Research",
        choices: [.init(id: "once", label: "Allow once"), .init(id: "deny", label: "Deny")],
        footer: nil, createdAt: WatchWireTests.date, deadline: nil)

    private var messages: [WatchMessage] {
        [.hello(watchToken: "ab12"), .hello(watchToken: nil), .fetch,
         .voiceNote(WatchVoiceNote(id: "n-1", transcript: "ship it", session: session, createdAt: Self.date)),
         .answer(requestID: "box:A-1", choiceID: "approve"),
         .call(.answer(callID: "c-1")), .call(.end(callID: "c-1")), .call(.mute(callID: "c-1", muted: true)),
         .snapshot(WatchSnapshot(signedIn: false, sessions: [session], requests: [request], call: live)),
         .voiceNoteResult(id: "n-1", outcome: .sent), .voiceNoteResult(id: "n-1", outcome: .failed("No chat")),
         .answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .sent),
         .answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .failed("Refused")),
         .answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .resolvedElsewhere),
         .answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .uncertain("No verdict")),
         .callState(.idle), .callState(live),
         .readiness(.rested, day: "2026-12-21"), .readiness(.unknown, day: nil),
         .readinessResult(sent: true), .readinessResult(sent: false),
         .voiceNote(WatchVoiceNote(id: "n-2", transcript: "Yes", session: session, createdAt: Self.date, isSpoken: false)),
         .readChat(session),
         .chat(WatchChat(sessionID: "tip", messages: [
            WatchChatMessage(id: "tip/row-1", role: .owner, text: "ship it", at: Self.date),
            WatchChatMessage(id: "tip/row-2", role: .jarvis, text: String(repeating: "a", count: 2_000), at: nil)], isWorking: true)),
         .chat(WatchChat(sessionID: "tip", failure: "JARVIS could not be reached.")),
         .log(["12:00:01 app: launch build 126", "12:00:02 app: entry button=mic hasChat=no onCall=no"]),
         .voiceNote(WatchVoiceNote(id: "n-3", transcript: "ship it", session: nil, createdAt: Self.date)),
         .voiceNoteResult(id: "n-3", outcome: .sent, session: session),
         .clipResult(WatchClipResult(id: "c-1", outcome: .sent, session: session, transcript: "ship it", isAsk: true)),
         .clipResult(WatchClipResult(id: "c-1", outcome: .failed("JARVIS could not be reached."), mayRetry: true))]
    }

    func testEveryMessageSurvivesTheTripThroughWatchConnectivity() {
        for message in messages {
            XCTAssertEqual(WatchMessage(dictionary: message.dictionary), message, "\(message)")
        }
    }

    func testTheKeysAreWhatTheOtherAppReads() throws {
        func object(_ message: WatchMessage) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        }
        let answer = try object(.answer(requestID: "box:A-1", choiceID: "approve"))
        XCTAssertEqual(answer["type"] as? String, "answer")
        XCTAssertEqual(answer["requestID"] as? String, "box:A-1")
        XCTAssertEqual(answer["choiceID"] as? String, "approve")

        let mute = try object(.call(.mute(callID: "c-1", muted: true)))
        XCTAssertEqual(mute["type"] as? String, "call")
        let event = try XCTUnwrap(mute["call"] as? [String: Any])
        XCTAssertEqual(event["event"] as? String, "mute")
        XCTAssertEqual(event["muted"] as? Bool, true)

        let hello = try object(.hello(watchToken: nil))
        XCTAssertEqual(hello["type"] as? String, "hello")
        XCTAssertNil(hello["watchToken"], "A Watch with no token yet sends no key; the phone reads it as optional")

        let verdict = try object(.answerResult(requestID: "run:s-7:r-1", choiceID: "once", outcome: .failed("Nope")))
        XCTAssertEqual((verdict["answerOutcome"] as? [String: Any])?["outcome"] as? String, "failed")
        XCTAssertEqual((verdict["answerOutcome"] as? [String: Any])?["reason"] as? String, "Nope")

        let note = WatchMessage.voiceNote(WatchVoiceNote(id: "n-1", transcript: "ship it", session: session,
                                                        createdAt: Self.date)).dictionary
        XCTAssertEqual((note["voiceNote"] as? [String: Any])?["createdAt"] as? Double,
                       Self.date.timeIntervalSince1970, "A date is a number, as the other app's decoder reads it")

        let word = try object(.readiness(.recover, day: "2026-12-21"))
        XCTAssertEqual(word["type"] as? String, "readiness")
        XCTAssertEqual(word["state"] as? String, "recover")
        XCTAssertEqual(word["day"] as? String, "2026-12-21", "The day it was read for: what the phone and the bridge take it for today by")
        XCTAssertEqual(Set(word.keys), ["type", "state", "day"], "The word and its day alone cross: no sleep or HRV number rides on it")

        let taken = try object(.readinessResult(sent: false))
        XCTAssertEqual(taken["type"] as? String, "readinessResult")
        XCTAssertEqual(taken["sent"] as? Bool, false)
    }

    func testAMessageThisBuildDoesNotKnowIsDroppedNotFatal() {
        XCTAssertNil(WatchMessage(dictionary: ["type": "teleport"]))
        XCTAssertNil(WatchMessage(dictionary: ["type": 7]))
        XCTAssertNil(WatchMessage(dictionary: ["nope": 1]))
    }

    func testAChatFromANewerPhoneIsReadOrDroppedNeverFatal() {
        let bare: [String: Any] = ["type": "chat", "chat": ["sessionID": "tip", "colour": "cyan"]]
        XCTAssertEqual(WatchMessage(dictionary: bare), .chat(WatchChat(sessionID: "tip")), "What it does not say reads as nothing")
        let stranger: [String: Any] = ["type": "chat", "chat": ["sessionID": "tip", "messages": [["id": "1", "role": "oracle"]]]]
        XCTAssertNil(WatchMessage(dictionary: stranger), "A speaker this build has no name for is not shown as anyone else")
        XCTAssertNil(WatchMessage(dictionary: ["type": "readChat"]), "No chat named: nothing to read")
    }

    func testANoteFromAWatchThatDoesNotSayReadsAsSpoken() throws {
        var note = WatchMessage.voiceNote(WatchVoiceNote(id: "n-1", transcript: "Yes", session: session, isSpoken: false)).dictionary
        var body = try XCTUnwrap(note["voiceNote"] as? [String: Any])
        body["spoken"] = nil
        note["voiceNote"] = body
        guard case .voiceNote(let read)? = WatchMessage(dictionary: note) else { return XCTFail("A note") }
        XCTAssertTrue(read.isSpoken)
    }

    func testASleepWordThisBuildHasNoNameForReadsAsUnknownNotDropped() {
        XCTAssertEqual(WatchMessage(dictionary: ["type": "readiness", "state": "sparkling", "day": "2026-12-21"]),
                       .readiness(.unknown, day: "2026-12-21"), "A newer Watch's word is a day with nothing to say, and the Watch is still answered")
    }

    func testAWordFromAWatchThatStampsNoDayReadsWithoutOne() {
        XCTAssertEqual(WatchMessage(dictionary: ["type": "readiness", "state": "rested"]), .readiness(.rested, day: nil),
                       "A Watch on an older build sends no day; the phone reads it, and has no day to take it for today by")
    }

    func testARequestFromAnOlderPhoneReadsWithoutItsNewerFields() throws {
        let json = #"{"id":"run:s-7:r-1","title":"rm -rf build","choices":[{"id":"deny","label":"Deny"}]}"#
        let request = try JSONDecoder().decode(WatchRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.kind, .command)
        XCTAssertEqual(request.detail, "")
        XCTAssertNil(request.footer)
    }

    // MARK: Requests and calls by their ids

    func testARequestIDNamesItsBoxApprovalOrItsSession() {
        XCTAssertEqual(WatchRequestID.box("A-1"), "box:A-1")
        XCTAssertEqual(WatchRequestID.runtime(sessionID: "s-7", requestID: "r-1"), "run:s-7:r-1")
        XCTAssertEqual(WatchRequestID.boxID("box:A-1"), "A-1")
        XCTAssertNil(WatchRequestID.boxID("run:s-7:r-1"))
        XCTAssertEqual(WatchRequestID.runtime("run:s-7:r-1")?.sessionID, "s-7")
        XCTAssertEqual(WatchRequestID.runtime("run:s-7:r-1")?.requestID, "r-1")
        XCTAssertNil(WatchRequestID.runtime("run:s-7:"), "No request to address: nothing is guessed")
        XCTAssertNil(WatchRequestID.runtime("box:A-1"))
    }

    func testAMirrorSaysWhetherTheCallIsUpOrOver() {
        func state(_ id: String?, _ state: String) -> WatchCallState {
            WatchCallState(callID: id, state: state, muted: false, transcript: nil)
        }
        XCTAssertFalse(state("c-1", "ringing").isUp)
        XCTAssertTrue(state("c-1", "connecting").isUp)
        XCTAssertTrue(state("c-1", "active · speaking").isUp)
        XCTAssertFalse(state(nil, "active").isUp, "A call the phone placed itself is no Watch's to mirror")
        XCTAssertTrue(state("c-1", "idle").isEnded, "Named, so a Watch still ringing that call knows it is over")
        XCTAssertTrue(state("c-1", "failed: gateway down").isEnded)
        XCTAssertTrue(WatchCallState.idle.isEnded)
        XCTAssertFalse(state("c-1", "ringing").isEnded)
    }

    func testARedeliveredPushRingsOnce() {
        var redelivery = WatchCallRedelivery()
        let now = Date(timeIntervalSince1970: 1_794_500_000)
        XCTAssertEqual(redelivery.verdict(for: "c-1", ringingCallID: nil, now: now), .ring)
        XCTAssertEqual(redelivery.verdict(for: "c-1", ringingCallID: "c-1", now: now), .reportDuplicate,
                       "The same call again while it rings is reported under the ringing call, not stacked")
        XCTAssertEqual(redelivery.verdict(for: "c-2", ringingCallID: "c-1", now: now), .reportEnded,
                       "One call at a time")
        redelivery.rememberEnded("c-1", now: now)
        XCTAssertEqual(redelivery.verdict(for: "c-1", ringingCallID: nil, now: now), .reportEnded,
                       "A call that just ended does not ring again")
        XCTAssertEqual(redelivery.verdict(for: "c-1", ringingCallID: nil, now: now.addingTimeInterval(WatchCallRedelivery.window + 1)),
                       .ring, "Only within the window")
    }

    // MARK: Arrivals

    func testTheArrivalsInASnapshotAreTheRequestsTheLastOneDidNotHold() {
        let other = WatchRequest(id: "box:A-2", kind: .approval, title: "Ship", detail: "", subject: "", session: "Krendora",
                                 choices: [], footer: nil, createdAt: Self.date, deadline: nil)
        let first = WatchSnapshot(requests: [request])
        XCTAssertEqual(WatchSnapshot().arrivals(since: nil), [])
        XCTAssertEqual(first.arrivals(since: nil).map(\.id), [request.id],
                       "A Watch that has heard nothing is told of everything waiting")
        XCTAssertEqual(first.arrivals(since: first), [], "An unchanged list wakes nobody")
        XCTAssertEqual(WatchSnapshot(requests: [request, other]).arrivals(since: first).map(\.id), [other.id])
    }

    // MARK: The outbox

    private func note(_ id: String) -> WatchVoiceNote {
        WatchVoiceNote(id: id, transcript: id, session: session, createdAt: Self.date)
    }

    func testANoteThePhoneRefusesStaysWaitingWithItsReasonAndIsNotSentAgainOnItsOwn() {
        var outbox = WatchVoiceNoteOutbox()
        outbox.enqueue(note("n1"))
        outbox.enqueue(note("n2"))
        outbox.refuse(id: "n1", reason: "JARVIS could not be reached.")
        XCTAssertEqual(outbox.notes.map(\.id), ["n1", "n2"], "A refused note is kept, not dropped")
        XCTAssertEqual(outbox.refusals["n1"], "JARVIS could not be reached.")
        XCTAssertEqual(outbox.unsent.map(\.id), ["n2"], "The next flush sends the rest, and leaves it for the owner")
        outbox.refuse(id: "gone", reason: "Late word about a note that left")
        XCTAssertEqual(outbox.refusals["gone"], nil, "A refusal names a note still waiting")
        outbox.retry(id: "n1")
        XCTAssertEqual(outbox.unsent.map(\.id), ["n1", "n2"], "The owner tried again: it goes with the rest")
    }

    func testTheOutboxKeepsNotesOldestFirstAndRefusesWhenFull() {
        var outbox = WatchVoiceNoteOutbox()
        for index in 0..<WatchVoiceNoteOutbox.limit { XCTAssertTrue(outbox.enqueue(note("n\(index)"))) }
        XCTAssertFalse(outbox.enqueue(note("late")), "A full outbox says so, rather than dropping a note it said was kept")
        XCTAssertEqual(outbox.notes.map(\.id), (0..<WatchVoiceNoteOutbox.limit).map { "n\($0)" })
        XCTAssertTrue(outbox.enqueue(note("n3")), "A note sent again replaces the one it repeats")
        XCTAssertEqual(outbox.notes.filter { $0.id == "n3" }.count, 1)
    }

    func testTheOutboxSurvivesALaunch() {
        var outbox = WatchVoiceNoteOutbox()
        outbox.enqueue(note("n1"))
        outbox.enqueue(note("n2"))
        outbox.refuse(id: "n1", reason: "JARVIS could not be reached.")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        outbox.save(to: url)
        XCTAssertEqual(WatchVoiceNoteOutbox.load(from: url), outbox)
    }

    func testAFileFromBeforeRefusalsWereKeptStillGivesItsNotes() throws {
        let older = Data("""
            {"notes":[{"id":"n1","transcript":"ship it","session":{"id":"tip","profile":"default","title":"Plan","preview":""},"createdAt":1794500000}]}
            """.utf8)
        let outbox = try JSONDecoder().decode(WatchVoiceNoteOutbox.self, from: older)
        XCTAssertEqual(outbox.notes.map(\.id), ["n1"], "Notes kept by an earlier build still go out")
        XCTAssertEqual(outbox.unsent.map(\.id), ["n1"])
    }

    func testANoteThatNamesNoChatAndTheChatThePhoneChoseAreOnTheWire() throws {
        let note = WatchVoiceNote(id: "n-3", transcript: "ship it", session: nil, createdAt: Self.date)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(WatchMessage.voiceNote(note))) as? [String: Any])
        let wire = try XCTUnwrap(object["voiceNote"] as? [String: Any])
        XCTAssertNil(wire["session"], "No chat named: the key is left out, and the phone picks its newest")

        // A phone on an older build answers without the chat it chose.
        let older: [String: Any] = ["type": "voiceNoteResult", "noteID": "n-3", "outcome": ["outcome": "sent"]]
        XCTAssertEqual(WatchMessage(dictionary: older), .voiceNoteResult(id: "n-3", outcome: .sent, session: nil))
        // A trace with nothing readable in it is an empty batch, not an unknown message.
        XCTAssertEqual(WatchMessage(dictionary: ["type": "log"]), .log([]))
    }

    // MARK: Recorded notes

    func testAClipsMetadataSaysWhatTheNoteIsAndSurvivesTheTrip() {
        for clip in [WatchClip(id: "c-1", recordedAt: Self.date, isAsk: true),
                     WatchClip(id: "c-2", recordedAt: Self.date, session: session)] {
            XCTAssertTrue(PropertyListSerialization.propertyList(clip.metadata, isValidFor: .binary),
                          "WatchConnectivity takes a property list alone")
            XCTAssertEqual(WatchClip(metadata: clip.metadata, fileName: "x.m4a"), clip)
        }
    }

    func testAClipWhoseMetadataCannotBeReadIsStillANoteForANewChat() {
        let bare = WatchClip(metadata: ["id": "c-9", "colour": "cyan"], fileName: "x.m4a")
        XCTAssertEqual(bare.id, "c-9")
        XCTAssertFalse(bare.isAsk)
        XCTAssertNil(bare.session)
        XCTAssertEqual(WatchClip(metadata: nil, fileName: "c-7.m4a").id, "c-7", "The file is named by the clip's id")
        XCTAssertEqual(WatchClip(metadata: ["id": 7], fileName: "c-8.m4a").id, "c-8")
    }

    func testAClipResultFromAnotherBuildReadsWithWhatItSays() {
        let older: [String: Any] = ["type": "clipResult", "clip": ["id": "c-1", "outcome": ["outcome": "sent"], "colour": "cyan"]]
        XCTAssertEqual(WatchMessage(dictionary: older), .clipResult(WatchClipResult(id: "c-1", outcome: .sent)))
        XCTAssertNil(WatchMessage(dictionary: ["type": "clipResult", "clip": ["id": "c-1"]]), "No outcome is no verdict")
    }

    func testAPhoneWithNoCallEndsOnlyACallTheWatchWasOn() {
        // A phone that restarted no longer names the call. Read as "another call", that left the
        // Watch holding one that was over, and every tap from outside was dropped for it.
        XCTAssertTrue(WatchCallState.idle.ends(trackedID: "c-1", isAnswered: true))
        XCTAssertFalse(WatchCallState.idle.ends(trackedID: "c-1", isAnswered: false), "A stale idle cannot drop a fresh ring")
        let over = WatchCallState(callID: "c-1", state: "idle", muted: false, transcript: nil)
        XCTAssertTrue(over.ends(trackedID: "c-1", isAnswered: false))
        XCTAssertFalse(over.ends(trackedID: "c-2", isAnswered: true), "Another call's end is no concern of this one")
        XCTAssertFalse(live.ends(trackedID: "c-1", isAnswered: true), "A call that is up is not over")
    }
}
