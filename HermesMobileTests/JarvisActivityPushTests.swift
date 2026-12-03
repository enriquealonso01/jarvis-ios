import XCTest
@testable import HermesMobile

/// A Hermes session's Live Activity on the JARVIS host (JARVIS): its push token goes to the
/// push bridge (`JarvisActivityPush`), and an activity no chat is feeding is settled against
/// the host's live list (`HermesRunSettlement`).
@MainActor final class JarvisActivityPushTests: XCTestCase {
    private let server = URL(string: "https://jarvis.enriquecodes.com")!

    @MainActor private final class Bridge {
        var calls: [(path: String, body: [String: String])] = []
        var status = 200
        var fails = false

        func send(_ path: String, _ body: [String: Any]) async throws -> Int {
            calls.append((path, body.compactMapValues { $0 as? String }))
            if fails { throw URLError(.notConnectedToInternet) }
            return status
        }
    }

    func testATokenIsRegisteredOnceThenRetiredWithItsActivity() async {
        let bridge = Bridge()
        let push = JarvisActivityPush(send: { try await bridge.send($0, $1) })

        await push.register(owner: "activity-1", server: server, sessionID: "20261201_212425_1fb19f", token: "ab12")
        XCTAssertTrue(push.isRegistered("activity-1"))
        // The same token again (ActivityKit repeats it on every observe) asks nothing new.
        await push.register(owner: "activity-1", server: server, sessionID: "20261201_212425_1fb19f", token: "ab12")
        XCTAssertEqual(bridge.calls.map(\.path), ["activities/register"])
        XCTAssertEqual(bridge.calls[0].body, ["owner": "activity-1", "session_id": "20261201_212425_1fb19f", "token": "ab12"])

        await push.retire(owner: "activity-1", server: server, sessionID: "20261201_212425_1fb19f")
        XCTAssertFalse(push.isRegistered("activity-1"))
        XCTAssertEqual(bridge.calls.map(\.path), ["activities/register", "activities/retire"])
        XCTAssertEqual(bridge.calls[1].body, ["owner": "activity-1"])
    }

    func testAMovedSessionKeyRegistersAgain() async {
        let bridge = Bridge()
        let push = JarvisActivityPush(send: { try await bridge.send($0, $1) })

        await push.register(owner: "activity-1", server: server, sessionID: "old-key", token: "ab12")
        await push.register(owner: "activity-1", server: server, sessionID: "new-key", token: "ab12")

        XCTAssertTrue(push.isRegistered("activity-1"))
        XCTAssertEqual(bridge.calls.compactMap { $0.body["session_id"] }, ["old-key", "new-key"])
    }

    func testARefusedOrUnreachableBridgeLeavesTheActivityUnregistered() async {
        let bridge = Bridge()
        let push = JarvisActivityPush(send: { try await bridge.send($0, $1) })

        bridge.status = 503
        await push.register(owner: "refused", server: server, sessionID: "s1", token: "ab12")
        XCTAssertFalse(push.isRegistered("refused"))

        bridge.fails = true
        await push.register(owner: "offline", server: server, sessionID: "s2", token: "cd34")
        XCTAssertFalse(push.isRegistered("offline"))
        let settled = await push.awaitRegistration("offline", limit: .milliseconds(1))
        XCTAssertFalse(settled)
    }

    func testOnlyTheJarvisHostIsCovered() {
        XCTAssertTrue(JarvisActivityPush.covers(server))
        XCTAssertFalse(JarvisActivityPush.covers(URL(string: "https://hermes.example")!))
    }

    // MARK: Settling against the host's live list

    private let started = Date(timeIntervalSince1970: 1_000)

    private func shown(_ status: AgentRunActivityStatus, stale: Bool) -> AgentRunActivityAttributes.ContentState {
        AgentRunActivityAttributes.ContentState(sessionID: "hermes:default:s1", sessionTitle: "Plan the trip", status: status,
                                                currentActivity: status.title, startedAt: started, updatedAt: started,
                                                isStale: stale)
    }

    private func states(_ status: String?) -> [String: HermesRunSettlement.State] {
        let items: [BotJSON] = status.map { [BotJSON.object(["session_key": .string("s1"), "status": .string($0)])] } ?? []
        return HermesRunSettlement.states(items)
    }

    private func action(_ status: String?, shown: AgentRunActivityAttributes.ContentState, pushDriven: Bool = false,
                        after seconds: TimeInterval = 120) -> HermesRunSettlement.Action {
        HermesRunSettlement.action(keys: ["s1"], states: states(status), shown: shown, startedAt: started,
                                   isPushDriven: pushDriven, now: started.addingTimeInterval(seconds))
    }

    func testAnActivityWhoseRunTheHostNoLongerListsEnds() {
        let frozen = shown(.runningCommand, stale: true)

        XCTAssertEqual(action("idle", shown: frozen), .end)
        XCTAssertEqual(action(nil, shown: frozen), .end)
        // The bridge's pushes drive it while it runs, yet its end is still settled here.
        XCTAssertEqual(action(nil, shown: frozen, pushDriven: true), .end)
        // A run seconds old may not be listed yet.
        XCTAssertEqual(action(nil, shown: frozen, after: 2), .keep)
    }

    func testAnActivityWhoseRunGoesOnShowsThatInsteadOfItsLastFrame() {
        guard case .show(let working) = action("working", shown: shown(.runningCommand, stale: true)) else {
            return XCTFail("a stale activity of a running session should be written")
        }
        XCTAssertFalse(working.isStale)
        XCTAssertEqual(working.status, .thinking)

        guard case .show(let waiting) = action("waiting", shown: shown(.thinking, stale: false)) else {
            return XCTFail("a session waiting for the user should say so")
        }
        XCTAssertEqual(waiting.status, .waiting)

        // Already right: nothing is written, so a poll every few seconds costs no update.
        XCTAssertEqual(action("working", shown: working), .keep)
        // Pushes own what a registered activity shows.
        XCTAssertEqual(action("working", shown: shown(.runningCommand, stale: true), pushDriven: true), .keep)
    }
}
