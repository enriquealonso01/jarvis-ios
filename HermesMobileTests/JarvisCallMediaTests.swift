import Security
import XCTest
@testable import HermesMobile

/// The LiveKit call's contract with the JARVIS host and the voice worker: which media a launch
/// uses (`/voice/config`), what a `/voice/token` answer means, how the agent's `lk.agent.state`
/// reaches the voice screen, the transcript line, and the before-first-unlock gate.
@MainActor
final class JarvisCallMediaTests: XCTestCase {
    // MARK: /voice/config

    func testConfigPicksTheMediaAndPaths() {
        let body = Data(#"{"phone_media": "webrtc", "token": "/voice/token", "hangup": "/voice/hangup", "health": "/voice/health"}"#.utf8)
        let config = JarvisVoiceConfig.launchValue(status: 200, body: body)
        XCTAssertEqual(config.media, .webrtc)
        XCTAssertEqual(config.tokenPath, "/voice/token")
        XCTAssertEqual(config.hangupPath, "/voice/hangup")

        let livekit = JarvisVoiceConfig.launchValue(status: 200, body: Data(#"{"phone_media": "livekit"}"#.utf8))
        XCTAssertEqual(livekit.media, .livekit)
        XCTAssertEqual(livekit.tokenPath, "/voice/token", "a missing path keeps the contract's")
    }

    func testUnreadableConfigFallsBackToLiveKit() {
        XCTAssertEqual(JarvisVoiceConfig.launchValue(status: nil, body: nil).media, .livekit, "no answer within 3 s")
        XCTAssertEqual(JarvisVoiceConfig.launchValue(status: 503, body: Data(#"{"phone_media": "webrtc"}"#.utf8)).media, .livekit)
        XCTAssertEqual(JarvisVoiceConfig.launchValue(status: 200, body: Data("<html>".utf8)).media, .livekit)
        XCTAssertEqual(JarvisVoiceConfig.launchValue(status: 200, body: Data(#"{"phone_media": "sip"}"#.utf8)).media, .livekit,
                       "a media this build does not know")
    }

    // MARK: /voice/token

    func testTokenGrant() throws {
        let body = Data(#"{"url": "wss://jarvis.livekit.cloud", "token": "eyJ.jwt", "call_id": "c-17"}"#.utf8)
        let grant = try JarvisVoiceAPI.grant(status: 200, body: body).get()
        XCTAssertEqual(grant, JarvisVoiceAPI.Grant(url: "wss://jarvis.livekit.cloud", token: "eyJ.jwt", callID: "c-17"))
        XCTAssertEqual(JarvisVoiceAPI.grant(status: 200, body: Data(#"{"url": "wss://x", "call_id": "c"}"#.utf8)),
                       .failure(.badResponse))
    }

    func testTokenRefusals() {
        XCTAssertEqual(JarvisVoiceAPI.grant(status: 401, body: Data()), .failure(.signInAgain))
        XCTAssertEqual(JarvisVoiceAPI.grant(status: 429, body: Data()), .failure(.tooManyCalls))
        XCTAssertEqual(JarvisVoiceAPI.grant(status: 503, body: Data(#"{"error": "LiveKit month at 90%"}"#.utf8)),
                       .failure(.unavailable("LiveKit month at 90%")), "the host's reason reaches the screen")
        XCTAssertEqual(JarvisVoiceAPI.grant(status: 500, body: Data()), .failure(.http(500)))
    }

    func testCallFromAChatNamesTheChat() {
        let body = JarvisVoiceAPI.grantBody(reason: "", chat: CallChatLink(profile: "ios", session: "20261206_abc"))
        XCTAssertEqual(body["surface"] as? String, "ios")
        let chat = body["chat"] as? [String: String]
        XCTAssertEqual(chat?["profile"], "ios")
        XCTAssertEqual(chat?["session"], "20261206_abc")
    }

    func testCallFromElsewhereNamesNoChat() {
        XCTAssertNil(JarvisVoiceAPI.grantBody(reason: "")["chat"])
        XCTAssertNil(JarvisVoiceAPI.grantBody(reason: "JARVIS call")["chat"])
    }

    func testChatWithoutAProfileIsTheDefaultProfile() {
        for profile in [nil, ""] as [String?] {
            let chat = JarvisVoiceAPI.grantBody(reason: "", chat: CallChatLink(profile: profile, session: "k"))["chat"] as? [String: String]
            XCTAssertEqual(chat?["profile"], "default")
        }
    }

    // MARK: Agent state

    func testAgentStateDrivesTheVoiceScreen() {
        func phase(_ agentState: String) -> JarvisVoicePhase? {
            JarvisAgentState.callState(for: agentState).map { JarvisVoicePhase.from(callState: $0, hasActiveCall: true) }
        }
        XCTAssertEqual(phase("listening"), .listening)
        XCTAssertEqual(phase("thinking"), .thinking)
        XCTAssertEqual(phase("speaking"), .speaking)
        XCTAssertNil(JarvisAgentState.callState(for: "initializing"), "not answered yet")
        XCTAssertNil(JarvisAgentState.callState(for: nil))
    }

    // MARK: Transcript

    func testTranscriptChunksAddUpAndANewSegmentReplaces() {
        var line = JarvisTranscriptLine()
        _ = line.add(chunk: "Ready", segmentID: "s1", streamID: "a")
        XCTAssertEqual(line.add(chunk: ", sir.", segmentID: "s1", streamID: "a"), "Ready, sir.")
        XCTAssertEqual(line.add(chunk: "Done.", segmentID: "s2", streamID: "b"), "Done.")
    }

    // MARK: Before the first unlock

    func testBearerGateBeforeFirstUnlock() {
        XCTAssertEqual(JarvisCallBearerGate.decide(keychainStatus: errSecInteractionNotAllowed), .unlockFirst)
        XCTAssertEqual(JarvisCallBearerGate.decide(keychainStatus: errSecSuccess), .proceed)
        XCTAssertEqual(JarvisCallBearerGate.decide(keychainStatus: errSecItemNotFound), .proceed,
                       "no stored token: the sign-in mints one")
    }
}
