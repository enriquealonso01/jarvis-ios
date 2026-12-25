import CryptoKit
import XCTest
import WatchConnectivity
@testable import HermesMobile

/// Stands in for the Watch's `WCSession`: remembers what the phone sent, and how.
@MainActor
private final class WatchOnTheLine: WatchLinkSession {
    var isReachable = true
    /// A paired Watch with this app installed, as most tests assume.
    var hasWatch = true
    private(set) var activated = false
    private(set) var sent: [[String: Any]] = []    // for a Watch in reach
    private(set) var queued: [[String: Any]] = []  // user info: wakes a Watch that is not showing
    private(set) var latest: [[String: Any]] = []  // the application context: the last state of its kind
    /// Called with each message queued or kept, for a test that waits on one.
    var onQueued: ((WatchMessage?) -> Void)?
    var onKept: ((WatchMessage?) -> Void)?

    func activate(delegate: WCSessionDelegate) { activated = true }
    func send(_ message: [String: Any], completion: @escaping ((any Error)?) -> Void) {
        sent.append(message)
        completion(nil)
    }
    func queue(_ message: [String: Any]) {
        queued.append(message)
        onQueued?(WatchMessage(dictionary: message))
    }
    func keepLatest(_ message: [String: Any]) {
        latest.append(message)
        onKept?(WatchMessage(dictionary: message))
    }

    /// The call mirrors it was sent, in order.
    var callStates: [WatchCallState] {
        sent.compactMap { WatchMessage(dictionary: $0) }.compactMap {
            if case .callState(let state) = $0 { return state }
            return nil
        }
    }

    /// The snapshots it was sent, queued or left for the Watch.
    var snapshots: [WatchSnapshot] {
        (sent + queued + latest).compactMap { WatchMessage(dictionary: $0) }.compactMap {
            if case .snapshot(let snapshot) = $0 { return snapshot }
            return nil
        }
    }
}

/// `/bridge/approvals` in a test, as `JarvisApprovalsTests` stands in for it.
private final class BoxAPI: JarvisApprovalsAPI {
    var snapshot: JarvisApprovals.Snapshot
    /// Thrown by the next answer, as the bridge refuses one.
    var refusal: JarvisApprovals.Refusal?
    private(set) var decided: [(id: String, body: [String: Any])] = []

    init(snapshot: JarvisApprovals.Snapshot) { self.snapshot = snapshot }

    func list() async throws -> JarvisApprovals.Snapshot { snapshot }

    func decide(id: String, body: [String: Any]) async throws -> JarvisApproval? {
        if let refusal { throw refusal }
        decided.append((id, body))
        snapshot.pending.removeAll { $0.id == id }
        return nil
    }

    func register(alertToken: String?, signingKey: String?) async throws {}
}

/// The phone as the Watch's relay (`PhoneWatchLink`): it reads the Watch's snapshot from every
/// session, submits its voice notes to the chat the Watch showed, answers its requests with this
/// phone's key or the host's own `approval.respond`, and mirrors its call. Nothing is reported
/// as sent before the server said so.
@MainActor
final class PhoneWatchLinkTests: XCTestCase {

    private let server = URL(string: "https://jarvis.test")!

    /// One decision waiting in the JARVIS box. Its dates are far ahead, so it always sorts
    /// before a runtime request, which is dated when the phone first sees it.
    private let listing = Data("""
        {"ok": true, "count": 1, "now": 1794500000.1, "key_fingerprint": "65b6-0673-d6ed-884b", "alert_registered": true,
         "pending": [
          {"id": "A-1", "project": "krendora", "project_name": "Krendora", "type": "krendora.free-dead-channel",
           "subject": "jamie_fry", "adhoc": false, "kind": "decision", "title": "Free product from dead channel @jamie_fry",
           "evidence": "Instagram blocked since Nov 10", "evidence_source": "system", "links": [],
           "input": null, "created_at": 4102444800.0, "deadline_at": 4102448400.0, "state": "pending", "decided_at": null,
           "decided_via": null, "note": null, "result": null, "outcome": null, "can_retry": false,
           "session": {"id": "20261112_160419_ce1fd0", "profile": "krendora", "source": "hermex"}, "runs_action": true}],
         "recent": []}
        """.utf8)

    private let chat = WatchSession(id: "tip", profile: "default", title: "Plan", preview: "")
    /// Thirty-two constant bytes are always a valid key, so this cannot throw.
    private let signingKey = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))

    // MARK: Fixtures

    private func connection() -> BotConnection {
        BotConnection(id: UUID(), name: "JARVIS", address: server, username: "enrique",
                      password: "secret", hermesVersion: nil, installID: nil, headers: nil, oauth: nil)
    }

    /// A connection whose HTTP host answers `http` first, and whose socket `host` scripts.
    private func wired(_ host: BotSocketHost, http: @escaping (URLRequest) -> HermesHostFixture.Reply?) -> HermesConnection {
        HermesConnection(connection: connection(), configuration: HermesHostFixture.configuration(http),
                         gateway: .init(rpcDeadline: .seconds(5), socketFactory: { _ in
                             let socket = BotScriptedSocket()
                             socket.reply = { [weak socket, host] request in host.answerForTest(request, on: socket) }
                             return socket
                         }))
    }

    private func emptyBox() -> JarvisApprovalsStore {
        makeStore(BoxAPI(snapshot: .init(now: nil, keyFingerprint: nil, alertRegistered: false, pending: [], recent: [])))
    }

    private func makeStore(_ api: BoxAPI) -> JarvisApprovalsStore {
        let key = signingKey
        return JarvisApprovalsStore(api: api,
                                    signer: { try JarvisApprovalSigner(privateKey: key) },
                                    setBadge: { _ in }, defaults: UserDefaults(suiteName: "PhoneWatchLinkTests")!)
    }

    /// A `CallManager` with no provider: a test's seam answers for CallKit, so nothing is rung.
    private func idleCalls() -> CallManager { CallManager(requestingStartWith: { _, _ in }) }

    private func note(_ id: String = "n-1", _ transcript: String = "ship it") -> WatchVoiceNote {
        WatchVoiceNote(id: id, transcript: transcript, session: chat)
    }

    private func methods(_ host: BotSocketHost) -> [String] { host.requests.map { $0["method"].text ?? "" } }

    // MARK: The snapshot

    func testTheSnapshotListsChatsAndBothKindsOfRequestsNewestFirst() async throws {
        let host = BotSocketHost()
        host.always("profiles.list", .init(result: .object(["profiles": .array([.object(["id": .string("default")])])])))
        host.always("session.active_list", .init(result: .object(["sessions": .array([
            .object(["id": .string("s-7"), "session_key": .string("20261112_160419_ce1fd0"),
                     "title": .string("Research"), "status": .string("waiting")])])])))
        host.always("approval.pending", .init(result: .object(["approvals": .array([
            .object(["request_id": .string("r-1"), "command": .string("rm -rf build"),
                     "choices": .array([.string("once"), .string("deny")])])])])))
        let page = BotJSON.object(["sessions": .array([
            .object(["id": .string("tip"), "title": .string("Plan"), "preview": .string("ship it"), "last_active": .number(1_794_500_000)])])])
        let connection = wired(host) { request in
            request.url?.path == "/api/sessions" ? .json(200, page) : nil
        }
        let api = BoxAPI(snapshot: try JarvisApprovals.snapshot(from: listing))
        // The store has not read: no page has the box open. The snapshot reads it itself.
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: connection) }, approvals: makeStore(api), calls: idleCalls())

        let snapshot = await link.makeSnapshot()
        XCTAssertTrue(snapshot.signedIn)
        XCTAssertEqual(snapshot.sessions.map(\.id), ["tip"])
        XCTAssertEqual(snapshot.sessions.first?.profile, "default")
        XCTAssertEqual(snapshot.requests.map(\.id), ["box:A-1", "run:s-7:r-1"],
                       "One list, newest first, from the box and from a chat nobody has open, with no page open on either")
        let box = try XCTUnwrap(snapshot.requests.first)
        XCTAssertEqual(box.kind, .approval)
        XCTAssertEqual(box.title, "Free product from dead channel @jamie_fry")
        XCTAssertEqual(box.choices.map(\.id), ["deny", "approve"])
        XCTAssertEqual(box.session, "Krendora")
        XCTAssertEqual(snapshot.requests.last?.kind, .command)
    }

    func testAPhoneWithNoSignInTellsTheWatchSoAndRefusesWhatItAsks() async {
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls())

        let fetched = await link.handle(.fetch)
        XCTAssertEqual(fetched, WatchMessage.snapshot(WatchSnapshot(signedIn: false)), "The Watch then says to open JARVIS on iPhone")
        let sent = await link.handle(.voiceNote(note()))
        guard case .voiceNoteResult(_, .failed, _)? = sent else { return XCTFail("Not signed in is not sent: \(String(describing: sent))") }
        let answered = await link.handle(.answer(requestID: "run:s-7:r-1", choiceID: "once"))
        guard case .answerResult(_, _, .failed)? = answered else { return XCTFail("\(String(describing: answered))") }
    }

    // MARK: What the Watch asks

    func testAVoiceNoteGoesToItsChatAsTheOwnersMessageWithoutANewChat() async throws {
        let host = BotSocketHost()
        host.always("session.resume", .init(result: .object(["session_id": .string("runtime-tip"), "session_key": .string("tip")])))
        host.always("prompt.submit", .init(result: .object(["status": .string("queued")])))
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: self.wired(host) { _ in nil }) },
                                  approvals: emptyBox(), calls: idleCalls())

        let reply = await link.handle(.voiceNote(note("n-1", "  ship it  ")))
        XCTAssertEqual(reply, WatchMessage.voiceNoteResult(id: "n-1", outcome: .sent))
        let resume = try XCTUnwrap(host.requests.first { $0["method"].text == "session.resume" })
        XCTAssertEqual(resume["params"]["session_id"].text, "tip")
        XCTAssertEqual(resume["params"]["profile"].text, "default")
        XCTAssertEqual(resume["params"]["omit_messages"].flag, true)
        let submit = try XCTUnwrap(host.requests.first { $0["method"].text == "prompt.submit" })
        XCTAssertEqual(submit["params"]["session_id"].text, "runtime-tip", "The chat's runtime id, as the host resumed it")
        XCTAssertEqual(submit["params"]["text"].text, "🎤 ship it")
        XCTAssertFalse(methods(host).contains("session.create"), "A message in the chat the Watch showed, never a new chat")
    }

    func testAQuickReplyReachesItsChatAsPlainText() async throws {
        let host = BotSocketHost()
        host.always("session.resume", .init(result: .object(["session_id": .string("runtime-tip")])))
        host.always("prompt.submit", .init(result: .object(["status": .string("queued")])))
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: self.wired(host) { _ in nil }) },
                                  approvals: emptyBox(), calls: idleCalls())

        _ = await link.handle(.voiceNote(WatchVoiceNote(id: "n-1", transcript: "Go ahead", session: chat, isSpoken: false)))
        let submit = try XCTUnwrap(host.requests.first { $0["method"].text == "prompt.submit" })
        XCTAssertEqual(submit["params"]["text"].text, "Go ahead", "Tapped, not spoken: no voice note's marker")
    }

    // MARK: Reading a chat

    private func row(_ id: Double, _ role: String, _ text: String) -> BotJSON {
        .object(["id": .number(id), "role": .string(role), "content": .string(text), "timestamp": .number(1_794_500_000 + id)])
    }

    func testAChatIsReadAsThePhoneShowsItInPlainWordsWithWhetherJarvisIsWorking() async throws {
        let host = BotSocketHost()
        host.always("session.active_list", .init(result: .object(["sessions": .array([
            .object(["id": .string("s-7"), "session_key": .string("tip"), "status": .string("working")])])])))
        let rows: [BotJSON] = [row(1, "user", "🎤 ship it"), row(2, "tool", "{}"),
                               row(3, "assistant", "## Shipped\n**Build 121** is up.\nMEDIA:/root/shot.png")]
        let connection = wired(host) { request in
            request.url?.path == "/api/sessions/tip/messages" ? .json(200, .object(["messages": .array(rows)])) : nil
        }
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: connection) }, approvals: emptyBox(), calls: idleCalls())

        guard case .chat(let read)? = await link.handle(.readChat(chat)) else { return XCTFail("A chat") }
        XCTAssertNil(read.failure)
        XCTAssertEqual(read.isWorking, true)
        XCTAssertEqual(read.messages.map(\.role), [.owner, .jarvis], "Tool rows are the phone's to show")
        XCTAssertEqual(read.messages.map(\.text), ["ship it", "Shipped\nBuild 121 is up."])
        XCTAssertEqual(read.messages.first?.at, Date(timeIntervalSince1970: 1_794_500_001))
        XCTAssertFalse(methods(host).contains("session.resume"), "Reading attaches this phone to nothing")
    }

    func testAChatThatCannotBeReadSaysWhyInsteadOfLookingEmpty() async {
        let signedOut = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls())
        guard case .chat(let read)? = await signedOut.handle(.readChat(chat)) else { return XCTFail("A chat") }
        XCTAssertNotNil(read.failure)

        let host = BotSocketHost()
        host.always("session.active_list", .init(result: .object(["sessions": .array([])])))
        let connection = wired(host) { request in
            request.url?.path == "/api/sessions/tip/messages" ? .json(404, .object([:])) : nil
        }
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: connection) }, approvals: emptyBox(), calls: idleCalls())
        guard case .chat(let gone)? = await link.handle(.readChat(chat)) else { return XCTFail("A chat") }
        XCTAssertNotNil(gone.failure)
    }

    func testARichBlockReachesTheWristAsItsPlainWords() {
        let reply = """
            Pick one:
            ```jarvis-rich
            {"blocks": [{"id": "b1", "type": "poll", "props": {}, "fallbackText": "Ship now or wait?"}]}
            ```
            - Now is fine.
            """
        XCTAssertEqual(PhoneWatchLink.plainWords(reply), "Pick one:\nShip now or wait?\nNow is fine.")
    }

    func testANoteTheHostDidNotTakeIsNotReportedAsSent() async throws {
        let host = BotSocketHost()
        host.always("session.resume", .init(result: .object(["session_id": .string("runtime-tip")])))
        host.always("prompt.submit", .init(result: .object(["status": .string("rejected")])))
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: self.wired(host) { _ in nil }) },
                                  approvals: emptyBox(), calls: idleCalls())

        let reply = await link.handle(.voiceNote(note()))
        guard case .voiceNoteResult("n-1", .failed, _)? = reply else { return XCTFail("A note the host refused is not sent: \(String(describing: reply))") }
    }

    func testAnAnswerToABoxApprovalIsSignedOnThisPhoneAndSentThroughTheStore() async throws {
        let api = BoxAPI(snapshot: try JarvisApprovals.snapshot(from: listing))
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: makeStore(api), calls: idleCalls())

        // The Watch saw it in a snapshot; this phone's own list has not read it yet.
        let reply = await link.handle(.answer(requestID: "box:A-1", choiceID: "approve"))
        XCTAssertEqual(reply, WatchMessage.answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .sent))
        let sent = try XCTUnwrap(api.decided.first)
        XCTAssertEqual(sent.id, "A-1")
        XCTAssertEqual(sent.body["decision"] as? String, "approve")
        let exp = try XCTUnwrap(sent.body["exp"] as? Int)
        let message = JarvisApprovalSigner.canonicalMessage(id: "A-1", type: "krendora.free-dead-channel", subject: "jamie_fry",
                                                            decisionWord: "approve", input: nil, exp: exp)
        let signature = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(sent.body["signature"] as? String)))
        XCTAssertTrue(try signingKey.publicKey.isValidSignature(signature, for: message), "With this phone's key, as its own card answers")
    }

    func testABridgeRefusalComesBackInItsOwnWords() async throws {
        let api = BoxAPI(snapshot: try JarvisApprovals.snapshot(from: listing))
        let store = makeStore(api)
        await store.refresh()
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: store, calls: idleCalls())
        let ask = WatchMessage.answer(requestID: "box:A-1", choiceID: "approve")

        api.refusal = JarvisApprovals.Refusal(status: 409, detail: "This request was already decided.")
        let late = await link.handle(ask)
        XCTAssertEqual(late, WatchMessage.answerResult(requestID: "box:A-1", choiceID: "approve",
                                                        outcome: .failed("This request was already decided.")))

        // A body with no sentence of its own: the card's words for that status stand in.
        api.refusal = JarvisApprovals.Refusal(status: 403, detail: nil)
        let unregistered = await link.handle(ask)
        let cardWords = try XCTUnwrap(store.cardErrors["A-1"]?.message)
        XCTAssertEqual(unregistered, WatchMessage.answerResult(requestID: "box:A-1", choiceID: "approve", outcome: .failed(cardWords)))
    }

    func testAnAnswerToARuntimeRequestReachesItsSessionThoughNoChatHasItOpen() async throws {
        let host = BotSocketHost()
        host.always("approval.respond", .init(result: .object(["resolved": .number(1)])))
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: self.wired(host) { _ in nil }) },
                                  approvals: emptyBox(), calls: idleCalls())

        let reply = await link.handle(.answer(requestID: "run:s-7:r-1", choiceID: "once"))
        XCTAssertEqual(reply, WatchMessage.answerResult(requestID: "run:s-7:r-1", choiceID: "once", outcome: .sent))
        let sent = try XCTUnwrap(host.requests.first { $0["method"].text == "approval.respond" })
        XCTAssertEqual(sent["params"]["session_id"].text, "s-7", "The runtime id the wire id carries, as the live list gave it")
        XCTAssertEqual(sent["params"]["request_id"].text, "r-1")
        XCTAssertEqual(sent["params"]["choice"].text, "once")
    }

    func testOnlyAHostThatSaysItUnblockedTheRequestCountsAsSent() async throws {
        let host = BotSocketHost()
        host.next("approval.respond", .init(result: .object(["resolved": .number(0)])))
        host.next("approval.respond", .init(result: .object([:])))
        host.next("approval.respond", .init(error: -32000, message: "no such approval"))
        let link = PhoneWatchLink(link: nil, makeClient: { BotClient(http: self.wired(host) { _ in nil }) },
                                  approvals: emptyBox(), calls: idleCalls())
        let ask = WatchMessage.answer(requestID: "run:s-7:r-1", choiceID: "once")

        let already = await link.handle(ask)
        XCTAssertEqual(already, WatchMessage.answerResult(requestID: "run:s-7:r-1", choiceID: "once", outcome: .resolvedElsewhere),
                       "Resolved 0: the queue no longer held it")

        let noVerdict = await link.handle(ask)
        guard case .answerResult(_, _, .uncertain)? = noVerdict else { return XCTFail("No verdict is not a sent answer: \(String(describing: noVerdict))") }

        // The host's own refusal is a refusal, with its reason: not "uncertain", which would
        // ask the owner to check the chat before answering again.
        let refused = await link.handle(ask)
        guard case .answerResult("run:s-7:r-1", "once", .failed(let reason))? = refused,
              !reason.isEmpty else { return XCTFail("A refusal is failed with a reason: \(String(describing: refused))") }
    }

    // MARK: Sleep-aware JARVIS

    func testTheWatchsSleepWordIsHandedToTheBridgeAsTheWordAloneAndAnsweredInKind() async {
        let today = WatchReadiness.dayKey(for: Date())
        var handed: [(word: WatchReadiness, day: String)] = []
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls(),
                                  forwardReadiness: { word, day in handed.append((word, day)); return word != .recover })

        let rested = await link.handle(.readiness(.rested, day: today))
        XCTAssertEqual(rested, .readinessResult(sent: true))
        XCTAssertEqual(handed.map { $0.word }, [.rested], "The word alone crosses: nothing is read from the host for it")
        XCTAssertEqual(handed.map { $0.day }, [today], "Stamped with the day it was read for")

        // A bridge that would not take it is not reported as taken: the Watch says it again.
        let refused = await link.handle(.readiness(.recover, day: today))
        XCTAssertEqual(refused, .readinessResult(sent: false))

        // "unknown" is the Watch saying nothing: acknowledged, and never handed over.
        let nothing = await link.handle(.readiness(.unknown, day: today))
        XCTAssertEqual(nothing, .readinessResult(sent: true))
        XCTAssertEqual(handed.count, 2)

        let echo = await link.handle(.readinessResult(sent: true))
        XCTAssertNil(echo, "The phone's own word, echoed back, is dropped")
    }

    func testAWordReadForAnotherDayIsNotTodaysContextAndTheWatchIsToldToStopAsking() async {
        var handed: [WatchReadiness] = []
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls(),
                                  forwardReadiness: { word, _ in handed.append(word); return true })

        // Kept on the Watch while the iPhone was out of reach yesterday, and said this morning.
        let yesterday = WatchReadiness.dayKey(for: Date().addingTimeInterval(-26 * 3600))
        let stale = await link.handle(.readiness(.recover, day: yesterday))
        XCTAssertEqual(stale, .readinessResult(sent: true), "Acknowledged, so the Watch stops asking: retrying would never make it today's")
        // A Watch on an older build sends no day at all.
        let unstamped = await link.handle(.readiness(.rested, day: nil))
        XCTAssertEqual(unstamped, .readinessResult(sent: true))

        XCTAssertTrue(handed.isEmpty, "Neither reaches the bridge, which would stamp what arrives as now and make an old word today's")
    }

    // MARK: Lifecycle

    func testWithNoPairedWatchNoLoopStarts() async {
        let watch = WatchOnTheLine()
        watch.hasWatch = false
        let link = PhoneWatchLink(link: watch, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls())

        link.start()
        XCTAssertTrue(watch.activated, "The relay is ready for a Watch all the same")
        XCTAssertFalse(link.isReading, "A phone without a Watch reads nothing on a cadence")

        // What a ring or an approval push asks for. Starting the relay mirrors the call; what
        // must not go out is a snapshot, since none is read for a Watch that is not there.
        await link.refresh(force: true)
        XCTAssertTrue(watch.snapshots.isEmpty, "A ring or an approval push reads nothing for a Watch that is not there")

        // The Watch's first message says it exists: the reads begin from there.
        _ = await link.handle(.fetch)
        XCTAssertTrue(link.isReading)
        await link.stop()
        XCTAssertFalse(link.isReading)
    }

    // MARK: Calls

    func testCallEventsSteerTheCallAndReplyWithItsMirror() async {
        let standIn = WatchCallStandIn()
        let calls = CallManager(requestingStartWith: nil, answeringWith: standIn.answer, notifyingBridgeOfEnd: standIn.bridgeHeard)
        defer { calls.endActiveCall() }
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: calls)
        calls.handleVoIPPayload(["reason": "JARVIS call", "call_id": "c-1", "gateway_ws": "/voice-gw"])

        let muted = await link.handle(.call(.mute(callID: "c-1", muted: true)))
        XCTAssertEqual(muted, WatchMessage.callState(WatchCallState(callID: "c-1", state: "ringing", muted: true, transcript: nil)))

        let ended = await link.handle(.call(.end(callID: "c-1")))
        XCTAssertEqual(ended, WatchMessage.callState(WatchCallState(callID: "c-1", state: "idle", muted: true, transcript: nil)))
        XCTAssertEqual(standIn.ended, ["c-1"])
    }

    func testTheWatchHearsEachCallChangeWhileInReachAndOtherwiseGetsTheLatest() {
        let watch = WatchOnTheLine()
        let standIn = WatchCallStandIn()
        let calls = CallManager(requestingStartWith: nil, answeringWith: standIn.answer, notifyingBridgeOfEnd: standIn.bridgeHeard)
        defer { calls.endActiveCall() }
        let link = PhoneWatchLink(link: watch, makeClient: { nil }, approvals: emptyBox(), calls: calls)
        link.start()
        let ringing = WatchCallState(callID: "c-1", state: "ringing", muted: false, transcript: nil)

        calls.handleVoIPPayload(["reason": "JARVIS call", "call_id": "c-1", "gateway_ws": "/voice-gw"])
        XCTAssertEqual(watch.callStates.last, ringing, "In reach: sent at once")

        calls.endActiveCall() // declined on the phone
        XCTAssertEqual(watch.callStates.last, WatchCallState(callID: "c-1", state: "idle", muted: false, transcript: nil),
                       "So a Watch still ringing that call stops")

        watch.isReachable = false
        let heard = watch.callStates.count
        calls.handleVoIPPayload(["reason": "JARVIS call", "call_id": "c-2", "gateway_ws": "/voice-gw"])
        XCTAssertEqual(watch.callStates.count, heard, "Out of reach: nothing is sent")
        XCTAssertEqual(watch.latest.compactMap { WatchMessage(dictionary: $0) }.last,
                       WatchMessage.callState(WatchCallState(callID: "c-2", state: "ringing", muted: false, transcript: nil)),
                       "It waits as the application context, which the Watch reads when it comes back")
        XCTAssertEqual(watch.sent.count, heard, "And nothing else was sent either")
    }

    func testTheSnapshotGoesOutWhenItChangesAndOtherwiseOnce() async {
        let watch = WatchOnTheLine()
        let link = PhoneWatchLink(link: watch, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls())

        await link.refresh()
        await link.refresh()
        XCTAssertEqual(watch.sent.count, 1, "An unchanged snapshot is not sent again")

        watch.isReachable = false
        await link.refresh(force: true)
        XCTAssertEqual(watch.sent.count, 1)
        XCTAssertEqual(watch.latest.count, 1)
    }

    // MARK: Out of reach, and in the background

    func testARequestTheWatchHasNotHeardOfWakesAWatchOutOfReachAndNothingElseDoes() async throws {
        let watch = WatchOnTheLine()
        watch.isReachable = false
        let api = BoxAPI(snapshot: .init(now: nil, keyFingerprint: nil, alertRegistered: false, pending: [], recent: []))
        let store = makeStore(api)
        await store.refresh()
        let link = PhoneWatchLink(link: watch, makeClient: { nil }, approvals: store, calls: idleCalls())

        await link.refresh()
        await link.refresh(force: true)
        XCTAssertEqual(watch.queued.count, 0, "A snapshot with nothing new wakes nobody")
        XCTAssertEqual(watch.latest.count, 2, "It waits as the latest state instead")

        api.snapshot = try JarvisApprovals.snapshot(from: listing)
        await store.refresh()
        await link.refresh()
        XCTAssertEqual(watch.queued.count, 1, "A new request is queued, which the system delivers to a Watch that is not showing")
        guard case .snapshot(let snapshot)? = WatchMessage(dictionary: watch.queued[0]) else { return XCTFail("A snapshot") }
        XCTAssertEqual(snapshot.requests.map(\.id), ["box:A-1"])
        XCTAssertEqual(watch.sent.count, 0)
    }

    func testARingReadsTheHostAgainSoAWatchOutOfReachHearsWhatIsWaiting() async throws {
        let watch = WatchOnTheLine()
        watch.isReachable = false
        let api = BoxAPI(snapshot: .init(now: nil, keyFingerprint: nil, alertRegistered: false, pending: [], recent: []))
        let store = makeStore(api)
        await store.refresh()
        let standIn = WatchCallStandIn()
        let calls = CallManager(requestingStartWith: nil, answeringWith: standIn.answer, notifyingBridgeOfEnd: standIn.bridgeHeard)
        defer { calls.endActiveCall() }
        let link = PhoneWatchLink(link: watch, makeClient: { nil }, approvals: store, calls: calls)

        // The loop's first read: nothing is waiting, so nothing is queued. (The call mirror is
        // kept at once with the call as it is now; that is not the read.)
        let read = expectation(description: "the loop's first read")
        watch.onKept = { if case .snapshot? = $0 { read.fulfill() } }
        link.start()
        await fulfillment(of: [read], timeout: 5)
        watch.onKept = nil
        XCTAssertEqual(watch.queued.count, 0)

        // An approval lands while the phone is dark: the loop alone would take a cadence to see it.
        api.snapshot = try JarvisApprovals.snapshot(from: listing)
        await store.refresh()
        XCTAssertEqual(watch.queued.count, 0, "Nothing reads until something wakes the app")

        // The VoIP push wakes it: the ring reads at once.
        let queued = expectation(description: "the ring's read")
        watch.onQueued = { if case .snapshot? = $0 { queued.fulfill() } }
        calls.handleVoIPPayload(["reason": "JARVIS call", "call_id": "c-1", "gateway_ws": "/voice-gw"])
        await fulfillment(of: [queued], timeout: 5)
        watch.onQueued = nil
        // The loop ends here, with the test: a task left running would outlive the test that
        // started it.
        await link.stop()
        guard case .snapshot(let snapshot)? = WatchMessage(dictionary: watch.queued[0]) else { return XCTFail("A snapshot") }
        XCTAssertEqual(snapshot.requests.map(\.id), ["box:A-1"], "A Watch out of reach hears it while the phone rings")
        XCTAssertEqual(watch.callStates.count, 0, "Out of reach, the ring itself is only kept as the latest state")
        XCTAssertEqual(watch.latest.compactMap { WatchMessage(dictionary: $0) }.last,
                       WatchMessage.callState(WatchCallState(callID: "c-1", state: "ringing", muted: false, transcript: nil)))
    }

    // MARK: A note that names no chat, and the Watch's trace

    func testANoteThatNamesNoChatGoesToThePhonesNewestAndOneThatNamesItsOwnStays() {
        let newest = WatchSession(id: "new", profile: "default", title: "Newest", preview: "")
        let own = WatchSession(id: "tip", profile: "default", title: "Plan", preview: "")
        let unnamed = WatchVoiceNote(id: "n-1", transcript: "ship it", session: nil)
        XCTAssertEqual(PhoneWatchLink.destination(for: unnamed, newestFirst: [newest, own]), newest)
        XCTAssertNil(PhoneWatchLink.destination(for: unnamed, newestFirst: []), "No chat at all: said, not sent nowhere")
        let named = WatchVoiceNote(id: "n-2", transcript: "ship it", session: own)
        XCTAssertEqual(PhoneWatchLink.destination(for: named, newestFirst: [newest]), own)
    }

    func testTheWatchsTraceLinesAreKeptAndAnswerNothing() async {
        let link = PhoneWatchLink(link: nil, makeClient: { nil }, approvals: emptyBox(), calls: idleCalls())
        let reply = await link.handle(.log(["12:00:01 app: launch build 126"]))
        XCTAssertNil(reply, "A trace wants no answer")
    }

    // MARK: Recorded notes

    private let audio = Data("clip".utf8)

    /// Fresh defaults and a folder of its own, so no test hears of another's clips.
    private func clipLink(_ host: BotSocketHost? = nil, watch: WatchOnTheLine? = nil,
                          openNewChat: @escaping @MainActor (Data) async -> QuickVoiceSender.Delivery = { _ in
                              XCTFail("No new chat for this one")
                              return .failed("unreachable")
                          },
                          hear: @escaping @MainActor (Data, String) async -> QuickVoiceSender.Heard = { _, _ in
                              XCTFail("The new chat's own path transcribes")
                              return .nothing(reason: "unreachable", mayRetry: false)
                          }) -> (link: PhoneWatchLink, voiceNotes: VoiceNoteLocalStore) {
        let suite = "PhoneWatchLinkTests.clips.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let voiceNotes = VoiceNoteLocalStore(directory: folder)
        let link = PhoneWatchLink(link: watch, makeClient: { host.map { host in BotClient(http: self.wired(host) { _ in nil }) } },
                                  approvals: emptyBox(), calls: idleCalls(), openNewChat: openNewChat, hear: hear,
                                  voiceNotes: voiceNotes, defaults: defaults)
        return (link, voiceNotes)
    }

    private func delivered(_ words: String) -> QuickVoiceSender.Delivery {
        QuickVoiceSender.Delivery(outcome: .sent(URL(string: "hermes-agent://session?id=key-1")!),
                                  chat: HermesSessionDestination(server: server, profile: "ios-builder", key: "key-1"),
                                  transcript: words)
    }

    func testARecordedNoteThatNamesNoChatOpensANewOneAndTheWatchHearsWhich() async {
        var heard: [Data] = []
        let link = clipLink(openNewChat: { heard.append($0); return self.delivered("ship it") }).link

        let reply = await link.takeClip(WatchClip(id: "c-1", isAsk: true), audio: audio)
        XCTAssertEqual(heard, [audio], "The recording itself, through the phone's own Quick Voice")
        XCTAssertEqual(reply, .clipResult(WatchClipResult(
            id: "c-1", outcome: .sent, session: WatchSession(id: "key-1", profile: "ios-builder", title: "ship it", preview: "ship it"),
            transcript: "ship it", isAsk: true)))
    }

    func testARecordedReplyGoesIntoTheChatItNamesAndItsBubbleCanPlay() async throws {
        let host = BotSocketHost()
        host.always("session.resume", .init(result: .object(["session_id": .string("runtime-tip")])))
        host.always("prompt.submit", .init(result: .object(["status": .string("queued")])))
        let (link, voiceNotes) = clipLink(host, hear: { _, profile in
            XCTAssertEqual(profile, "default", "Heard on its chat's own Profile")
            return .words("ship it")
        })

        let reply = await link.takeClip(WatchClip(id: "c-1", session: chat), audio: audio)
        XCTAssertEqual(reply, .clipResult(WatchClipResult(id: "c-1", outcome: .sent, session: chat, transcript: "ship it")))
        let resume = try XCTUnwrap(host.requests.first { $0["method"].text == "session.resume" })
        XCTAssertEqual(resume["params"]["session_id"].text, "tip")
        let submit = try XCTUnwrap(host.requests.first { $0["method"].text == "prompt.submit" })
        XCTAssertEqual(submit["params"]["text"].text, "🎤 ship it")
        XCTAssertFalse(methods(host).contains("session.create"), "A reply opens no new chat")
        XCTAssertEqual(voiceNotes.audio(forMessageText: "🎤 ship it"), audio)
    }

    func testTheSameClipIsNeverSentTwice() async {
        var sends = 0
        let link = clipLink(openNewChat: { _ in sends += 1; return self.delivered("ship it") }).link
        let first = await link.takeClip(WatchClip(id: "c-1"), audio: audio)
        let again = await link.takeClip(WatchClip(id: "c-1"), audio: audio)
        XCTAssertEqual(sends, 1)
        XCTAssertNotNil(first)
        XCTAssertEqual(again, first, "The Watch hears the same word again")
        _ = await link.takeClip(WatchClip(id: "c-2"), audio: audio)
        XCTAssertEqual(sends, 2, "Another note is another chat")
    }

    func testAClipThatWentNowhereCanComeAgainAndOneThatMayHaveArrivedCannot() async {
        var answers: [QuickVoiceSender.Delivery] = [.failed("JARVIS could not be reached.", mayRetry: true), delivered("ship it")]
        let link = clipLink(openNewChat: { _ in answers.removeFirst() }).link
        let failed = await link.takeClip(WatchClip(id: "c-1"), audio: audio)
        XCTAssertEqual(failed, .clipResult(WatchClipResult(id: "c-1", outcome: .failed("JARVIS could not be reached."), mayRetry: true)))
        guard case .clipResult(let result)? = await link.takeClip(WatchClip(id: "c-1"), audio: audio) else { return XCTFail("A result") }
        XCTAssertEqual(result.outcome, .sent, "Try again on the Watch sends the same clip")

        var sends = 0
        let unsure = clipLink(openNewChat: { _ in sends += 1; return .failed("The note could not be sent.") }).link
        _ = await unsure.takeClip(WatchClip(id: "c-1"), audio: audio)
        _ = await unsure.takeClip(WatchClip(id: "c-1"), audio: audio)
        XCTAssertEqual(sends, 1)
    }

    func testAnEmptyClipIsSaidNotSent() async {
        let link = clipLink().link
        guard case .clipResult(let result)? = await link.takeClip(WatchClip(id: "c-1"), audio: nil) else { return XCTFail("A result") }
        guard case .failed(let reason) = result.outcome else { return XCTFail("Nothing arrived: nothing is sent") }
        XCTAssertFalse(reason.isEmpty)
    }

    func testTheIdsOfTakenClipsOutliveTheApp() {
        let suite = "PhoneWatchLinkTests.ledger"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var ledger = WatchClipLedger(defaults: defaults)
        XCTAssertEqual(ledger.take("c-1"), .new)
        var relaunched = WatchClipLedger(defaults: defaults)
        XCTAssertEqual(relaunched.take("c-1"), .taken(nil), "The phone app restarted mid-send: still not sent again")
    }
}
