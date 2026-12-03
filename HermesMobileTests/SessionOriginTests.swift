import XCTest
import Observation
@testable import HermesMobile

/// The Sessions list's origin filter and sections (JARVIS): where a session began, told from
/// the host's `source` and a call's title; the sections a list of rows falls into; and the
/// agents still working for a session, read from `delegation.status`.
@MainActor final class SessionOriginTests: XCTestCase {
    private let server = URL(string: "https://hermes.example")!
    private let connection = BotConnection(id: UUID(), name: "Mac", address: URL(string: "https://hermes.example")!,
                                           username: "user", password: "secret")
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "SessionOriginTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testOriginFollowsTheHostsSourceAndACallsTitle() {
        XCTAssertEqual(SessionOrigin.classify(source: "hermex", title: "Plan the trip"), .app)
        XCTAssertEqual(SessionOrigin.classify(source: "hermex", title: "Voice call · Dec 01, 16:24"), .call)
        XCTAssertEqual(SessionOrigin.classify(source: "voice", title: "Japan collab"), .call)
        XCTAssertEqual(SessionOrigin.classify(source: "signal", title: "Friendly greeting"), .signal)
        XCTAssertEqual(SessionOrigin.classify(source: "cli", title: "↔ Let’s work on the account studio changes · 1fb19"), .other)
        XCTAssertEqual(SessionOrigin.classify(source: "tui", title: nil), .other)
        // A new chat's placeholder has no source yet: it is the app's own.
        XCTAssertEqual(SessionOrigin.classify(source: nil, title: "New Chat"), .app)
    }

    func testAHostRowCarriesItsSourceToTheList() throws {
        let json = #"{"sessions":[{"id":"s1","title":"Thread","source":"signal","last_active":9},{"id":"s2","title":"Plain","last_active":8}]}"#
        let page = try JSONDecoder().decode(HermesSessionPage.self, from: Data(json.utf8))

        XCTAssertEqual(page.rows.map { $0.summary(in: "default").hermes?.source }, ["signal", nil])
    }

    func testACallRenamedAfterTheListSawItStaysACall() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "call", title: "Voice call · Dec 01, 16:24", lastActive: 5, source: "hermex")
        ])]
        let list = makeList(wire)
        await list.openHermes()
        XCTAssertEqual(list.sessions.map { list.origin(of: $0) }, [.call])

        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "call", title: "Japan collab and voice review", lastActive: 6, source: "hermex")
        ])]
        await list.refreshHermes()

        XCTAssertEqual(list.sessions.map(\.title), ["Japan collab and voice review"])
        XCTAssertEqual(list.sessions.map { list.origin(of: $0) }, [.call])
    }

    func testEachFilterCountsItsOwnRowsAndFlagsUnreadOnes() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "app", title: "Plan the trip", lastActive: 5, source: "hermex"),
            HermesSessionRow(id: "call", title: "Voice call · Dec 01, 16:24", lastActive: 4, unread: true, source: "hermex"),
            HermesSessionRow(id: "signal", title: "Thread", lastActive: 3, source: "signal"),
            HermesSessionRow(id: "handoff", title: "↔ Let’s work on the account studio changes · 1fb19", lastActive: 2,
                             source: "cli"),
            HermesSessionRow(id: "terminal", title: "Fix the build", lastActive: 1, source: "tui")
        ])]
        let list = makeList(wire)
        await list.openHermes()

        let summaries = list.originSummaries(list.sessions)
        XCTAssertEqual(summaries[.app], SessionOriginSummary(count: 1, needsAttention: false))
        XCTAssertEqual(summaries[.call], SessionOriginSummary(count: 1, needsAttention: true))
        XCTAssertEqual(summaries[.signal]?.count, 1)
        XCTAssertEqual(summaries[.other]?.count, 2)
        // The default filter leaves only what the user started in the app.
        XCTAssertEqual(list.sessions.filter { list.origin(of: $0) == .app }.map(\.sessionId), ["app"])
    }

    func testRowsFallIntoSectionsWithBusyOnesFirst() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // 2027-01-15 08:00 UTC.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func row(_ id: String, hoursAgo: Double, pinned: Bool = false) -> SessionSummary {
            HermesSessionRow(id: id, title: id, lastActive: now.timeIntervalSince1970 - hoursAgo * 3600, pinned: pinned)
                .summary(in: "default")
        }
        let rows = [row("pinned", hoursAgo: 60, pinned: true), row("today", hoursAgo: 1), row("yesterday", hoursAgo: 10),
                    row("week", hoursAgo: 60), row("busy", hoursAgo: 300), row("old", hoursAgo: 300)]

        let groups = SessionListGroup.groups(rows, isActive: { $0.sessionId == "busy" }, now: now, calendar: calendar)

        XCTAssertEqual(groups.map(\.kind), [.active, .pinned, .today, .yesterday, .week, .earlier])
        XCTAssertEqual(groups.map { $0.sessions.compactMap(\.sessionId) },
                       [["busy"], ["pinned"], ["today"], ["yesterday"], ["week"], ["old"]])
    }

    func testASessionWhoseAgentsStillWorkIsActiveAfterItsOwnReplyEnded() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "quiet", title: "Quiet", lastActive: 9, source: "hermex"),
            HermesSessionRow(id: "research", title: "Research", lastActive: 5, source: "hermex")
        ])]
        // No reply runs anywhere; two agents the research session started are still at work.
        wire.delegations = [
            .object(["owner_agent_session_id": .string("research"), "status": .string("running")]),
            .object(["owner_agent_session_id": .string("research"), "status": .string("running")]),
            .object(["owner_agent_session_id": .string("quiet"), "status": .string("completed")])
        ]
        let list = makeList(wire)
        await list.openHermes()
        await waitUntil("agents counted") { !list.hermesBackgroundWork.isEmpty }

        let research = list.sessions.first { $0.sessionId == "research" }!
        let quiet = list.sessions.first { $0.sessionId == "quiet" }!
        XCTAssertEqual(list.backgroundWork(for: research), 2)
        XCTAssertTrue(list.isActive(research))
        XCTAssertFalse(list.isActive(quiet))
        XCTAssertEqual(list.groups(list.sessions).first?.sessions.compactMap(\.sessionId), ["research"])
    }

    func testAChatJustStartedHereLeadsTheListUntilTheHostSaysWhatItIsDoing() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "busy", title: "Busy", lastActive: 5)])]
        wire.active = [.object(["session_key": .string("busy"), "status": .string("working")])]
        let list = makeList(wire)
        await list.openHermes()
        await waitUntil("busy row") { list.sessions.first.flatMap { list.attentionState(for: $0) } == .working }

        // New Session: its placeholder sits with the busy row, not under Today below it.
        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        XCTAssertEqual(list.groups(list.sessions).map(\.kind), [.active])
        XCTAssertEqual(list.groups(list.sessions).first?.sessions.count, 2)

        // Its own row arrives while the host has yet to say what runs: still with the active rows.
        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "new", title: "Plan the trip", lastActive: 9),
            HermesSessionRow(id: "busy", title: "Busy", lastActive: 5)
        ])]
        wire.holdsStatus = true
        list.noteHermesNewChat(id: chat.id, key: "new")
        await waitUntil("the new chat's own row") { list.sessions.contains { $0.title == "Plan the trip" } }
        XCTAssertEqual(list.groups(list.sessions).first?.sessions.compactMap(\.sessionId), ["new", "busy"])

        // The live-state read that follows lists no run for it: it settles under its day.
        wire.holdsStatus = false
        wire.release()
        await waitUntil("settled") { list.hermesStarting.isEmpty }
        XCTAssertEqual(list.groups(list.sessions).first?.sessions.compactMap(\.sessionId), ["busy"])
    }

    func testEveryLiveStateReadSettlesTheLiveActivities() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "a", title: "A", lastActive: 1)])]
        wire.active = [.object(["session_key": .string("a"), "status": .string("working")])]
        let settled = Settled()
        let list = makeList(wire, settle: { server, items in settled.reads.append((server, items)) })

        await list.openHermes()
        await waitUntil("state read") { list.attentionState(for: list.sessions[0]) == .working }

        XCTAssertEqual(settled.reads.first?.server, server)
        XCTAssertEqual(settled.reads.first?.items, wire.active)
    }

    @MainActor private final class Settled {
        var reads: [(server: URL, items: [BotJSON])] = []
    }

    private func makeList(_ wire: HermesSessionListWire,
                          settle: @escaping @MainActor (URL, [BotJSON]) -> Void = { _, _ in }) -> SessionListViewModel {
        SessionListViewModel(server: server, unreadStore: SessionUnreadStore(defaults: defaults), hermes: HermesSessionListSource(
            connection: connection, profile: "default", makeWire: { _ in wire }, preferences: defaults,
            changeDebounce: .zero, statusPollInterval: .seconds(3600), reconnectDelays: [.seconds(3600)],
            settleActivities: settle
        ))
    }

    /// Waits on observation of the list, never a clock, and fails once nothing changes for 5 s.
    private func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @escaping @MainActor () -> Bool) async {
        while !condition() {
            let changed = XCTestExpectation(description: description)
            withObservationTracking { _ = condition() } onChange: { changed.fulfill() }
            guard await XCTWaiter().fulfillment(of: [changed], timeout: 5) == .completed else {
                return XCTFail("Nothing changed while waiting for: \(description)", file: file, line: line)
            }
        }
    }
}
