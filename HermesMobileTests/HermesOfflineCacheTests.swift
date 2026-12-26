import Observation
import SwiftData
import XCTest
@testable import HermesMobile

/// A Hermes server's offline cache (#1054) from its screens: the Sessions list and a session's
/// chat write what they read, and show it, read-only, while they connect and while the host can't
/// be reached, until a read succeeds. The list runs on `HermesSessionListWire`, the chat on the scripted host below.
@MainActor final class HermesOfflineCacheTests: XCTestCase {
    private let server = URL(string: "https://hermes.example")!
    private let connection = BotConnection(id: UUID(), name: "Mac", address: URL(string: "https://hermes.example")!,
                                           username: "user", password: "secret")
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "HermesOfflineCacheTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Sessions list

    /// With the host unreachable, the list shows the Profile's cached rows, pinned first and with
    /// their read marks, under the cached-data state, and refuses changes. A legacy chain keeps
    /// its identity and opens by its tip. Reconnecting shows the host's rows in their place.
    func testAnUnreachableHostShowsTheCachedListUntilAReadSucceeds() async throws {
        let context = try makeContext()
        let rows = [
            HermesSessionRow(id: "new", title: "Newest", lastActive: 30, unread: true),
            HermesSessionRow(id: "tip", title: "Chain", lastActive: 20, lineageRootID: "root"),
            HermesSessionRow(id: "pin", title: "Pinned", lastActive: 10, pinned: true)
        ]
        let online = HermesSessionListWire()
        online.pages["default"] = [0: HermesSessionPage(rows: rows)]
        await makeList(online).openHermes(modelContext: context)

        let wire = HermesSessionListWire()
        wire.connectFailure = URLError(.cannotConnectToHost)
        let list = makeList(wire)
        await list.openHermes(modelContext: context)

        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertTrue(list.showsOfflineCache, "the rows shown while connecting become the offline state")
        XCTAssertNil(list.errorMessage)
        let shown = list.visibleSessions(searchText: "", selectedProjectID: nil)
        XCTAssertEqual(shown.map(\.title), ["Pinned", "Newest", "Chain"])
        XCTAssertTrue(SessionRowView.accessibilityStateLabels(for: shown[0], isViewingCachedData: true,
                                                              isCachedCopyProvisional: list.isCachedCopyProvisional).contains("Cached"))
        XCTAssertTrue(list.isUnread(shown[1]))
        XCTAssertEqual(shown[2].id, "root")
        XCTAssertEqual(shown[2].hermesTarget(listedIn: "default"), .session(profile: "default", key: "tip"))
        let renamed = await list.rename(shown[1], to: "Offline title")
        XCTAssertFalse(renamed)
        XCTAssertEqual(wire.changes, [])

        wire.connectFailure = nil
        wire.pages["default"] = [0: HermesSessionPage(rows: rows + [HermesSessionRow(id: "later", title: "Later", lastActive: 40)])]
        await list.openHermes()

        XCTAssertFalse(list.isViewingCachedData)
        XCTAssertEqual(list.visibleSessions(searchText: "", selectedProjectID: nil).map(\.title),
                       ["Pinned", "Later", "Newest", "Chain"])
    }

    /// A search typed while the list shows cached rows filters them at once, and asks the host
    /// once a read replaces them, so a match the cache lacks shows too.
    func testASearchWhileCachedReachesTheHostOnceItAnswers() async throws {
        let context = try makeContext()
        let rows = [HermesSessionRow(id: "plan", title: "Nimbus plan", lastActive: 20)]
        let online = HermesSessionListWire()
        online.pages["default"] = [0: HermesSessionPage(rows: rows)]
        await makeList(online).openHermes(modelContext: context)

        let wire = HermesSessionListWire()
        wire.connectFailure = URLError(.cannotConnectToHost)
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old chat", profile: "default"),
                                                        snippet: "the >>>nimbus<<< cluster")]
        let list = makeList(wire)
        await list.openHermes(modelContext: context)
        await list.searchSessions(query: "nimbus", debounceNanoseconds: 0)
        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan"])

        wire.connectFailure = nil
        wire.pages["default"] = [0: HermesSessionPage(rows: rows)]
        await list.openHermes()

        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan", "old"])
        XCTAssertEqual(wire.searches.map(\.query), ["nimbus"])
    }

    /// A refresh that falls back to cached rows while a search is active drops the host's
    /// matches, since search reads only cached rows then, and searches the host again once a read
    /// succeeds.
    func testARefreshThatFallsBackToTheCacheDropsTheHostsMatchesUntilItSearchesAgain() async throws {
        let context = try makeContext()
        let rows = [HermesSessionRow(id: "plan", title: "Nimbus plan", lastActive: 20)]
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: rows)]
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old chat", profile: "default"))]
        let list = makeList(wire)
        await list.openHermes(modelContext: context)
        await list.searchSessions(query: "nimbus", debounceNanoseconds: 0)
        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan", "old"])

        wire.pageFailure = .rejected(502)
        await list.refreshHermes()
        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan"])

        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "newer", title: "Newer chat", profile: "default"))]
        await list.refreshHermes()

        XCTAssertFalse(list.isViewingCachedData)
        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan", "newer"])
    }

    /// An empty list shows its cached rows while it connects, read-only but without the offline
    /// banner or Cached labels and with no loading skeleton; the host's first read replaces them.
    func testAListShowsItsCachedRowsWhileItConnects() async throws {
        let context = try makeContext()
        let rows = [HermesSessionRow(id: "a", title: "A", lastActive: 20), HermesSessionRow(id: "b", title: "B", lastActive: 10)]
        let online = HermesSessionListWire()
        online.pages["default"] = [0: HermesSessionPage(rows: rows)]
        await makeList(online).openHermes(modelContext: context)

        let wire = HermesSessionListWire()
        wire.holdsConnect = true
        wire.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "c", title: "C", lastActive: 30)] + rows)]
        let list = makeList(wire)
        let open = Task { await list.openHermes(modelContext: context) }
        await waitUntil("the cached rows show") { wire.connects == 1 && !list.sessions.isEmpty }

        XCTAssertEqual(list.sessions.map(\.title), ["A", "B"])
        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertTrue(list.isCachedCopyProvisional)
        XCTAssertFalse(list.showsOfflineCache)
        XCTAssertFalse(list.isLoading)
        XCTAssertFalse(SessionRowView.accessibilityStateLabels(for: list.sessions[0], isViewingCachedData: true,
                                                               isCachedCopyProvisional: true).contains("Cached"))
        let renamed = await list.rename(list.sessions[0], to: "Too soon")
        XCTAssertFalse(renamed)

        wire.release()
        await open.value

        XCTAssertFalse(list.isViewingCachedData)
        XCTAssertFalse(list.isCachedCopyProvisional)
        XCTAssertEqual(list.sessions.map(\.title), ["C", "A", "B"])
    }

    /// A host that answers and refuses drops the rows shown while connecting: the list says why,
    /// as it does with nothing cached.
    func testARefusedConnectDropsTheRowsShownWhileConnecting() async throws {
        let context = try makeContext()
        let online = HermesSessionListWire()
        online.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "a", title: "A", lastActive: 1)])]
        await makeList(online).openHermes(modelContext: context)

        let wire = HermesSessionListWire()
        wire.connectFailure = BotFailure.rejected(401)
        let list = makeList(wire)
        await list.openHermes(modelContext: context)

        XCTAssertEqual(list.sessions, [])
        XCTAssertFalse(list.isViewingCachedData)
        XCTAssertEqual(list.errorMessage, "Hermes didn't accept the username or password.")
    }

    /// The home's list, with no pick, shows the cached rows of the Profile it last read while it
    /// connects, without taking that Profile: the host still settles the one it lists.
    func testAListWithoutAPickShowsTheProfileItLastReadWhileItConnects() async throws {
        let context = try makeContext()
        let online = HermesSessionListWire()
        online.pages = ["research": [0: HermesSessionPage(rows: [HermesSessionRow(id: "r", title: "R", lastActive: 2)])]]
        await makeList(online, profile: "research").openHermes(modelContext: context)
        XCTAssertNil(defaults.string(forKey: HermesProfilePreference.key(for: server)), "reading a Profile is not picking it")

        let wire = HermesSessionListWire()
        wire.holdsConnect = true
        wire.pages = ["default": [0: HermesSessionPage(rows: [HermesSessionRow(id: "d", title: "D", lastActive: 1)])]]
        let list = makeList(wire, profile: nil)
        let open = Task { await list.openHermes(modelContext: context) }
        await waitUntil("the cached rows show") { wire.connects == 1 && !list.sessions.isEmpty }

        XCTAssertEqual(list.sessions.map(\.title), ["R"])
        XCTAssertTrue(list.isCachedCopyProvisional)
        XCTAssertNil(list.hermesProfile)

        wire.release()
        await open.value

        XCTAssertEqual(list.hermesProfile, "default")
        XCTAssertEqual(list.sessions.map(\.title), ["D"])
        XCTAssertEqual(HermesProfilePreference.lastListed(for: server, in: defaults), "default")
    }

    /// Rows shown while the list connects take no read mark, though the socket is up: Mark as
    /// Read is off and opening a row writes nothing, until the host's rows are in.
    func testRowsShownWhileConnectingWriteNoReadMark() async throws {
        let context = try makeContext()
        let rows = [HermesSessionRow(id: "a", title: "A", lastActive: 1, unread: true)]
        let online = HermesSessionListWire()
        online.pages["default"] = [0: HermesSessionPage(rows: rows)]
        await makeList(online).openHermes(modelContext: context)

        let wire = HermesSessionListWire()
        wire.holdsPages = true
        wire.pages["default"] = [0: HermesSessionPage(rows: rows)]
        let list = makeList(wire)
        let open = Task { await list.openHermes(modelContext: context) }
        await waitUntil("the socket is up and the page read waits") { wire.pageReads.count == 1 }
        let cached = try XCTUnwrap(list.sessions.first)

        XCTAssertTrue(list.isCachedCopyProvisional)
        XCTAssertFalse(list.canToggleUnread(cached))
        list.toggleUnread(cached)
        list.beginViewing(cached)
        XCTAssertTrue(list.isUnread(cached))
        XCTAssertEqual(wire.unreadWrites, [])

        wire.release()
        await open.value

        XCTAssertTrue(list.canToggleUnread(try XCTUnwrap(list.sessions.first)))
    }

    /// A row archived or deleted on the phone leaves the cache once the host confirms, though
    /// the list's later reads, a full page that doesn't reach its end, never sweep.
    func testArchivingOrDeletingARowDropsItsCachedCopy() async throws {
        let context = try makeContext()
        let others = (0..<100).map { HermesSessionRow(id: "s\($0)", title: "S\($0)", lastActive: Double(1_000 - $0)) }
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "a", title: "A", lastActive: 2_000),
                                                             HermesSessionRow(id: "b", title: "B", lastActive: 1_999)]
                                                       + others.prefix(98))]
        let list = makeList(wire)
        await list.openHermes(modelContext: context)
        let a = try XCTUnwrap(list.sessions.first { $0.sessionId == "a" })
        let b = try XCTUnwrap(list.sessions.first { $0.sessionId == "b" })

        wire.pages["default"] = [0: HermesSessionPage(rows: others)]
        let archived = await list.archive(a)
        let deleted = await list.delete(b)
        XCTAssertTrue(archived)
        XCTAssertTrue(deleted)
        await waitUntil("the list read again") { list.sessions.count == 100 && list.sessions.first?.sessionId == "s0" }

        let cached = try CacheStore.cachedHermesSessions(serverURL: server, profile: "default", in: context)
        XCTAssertEqual(cached.compactMap(\.sessionId), others.map(\.id))
    }

    // MARK: A session's chat

    /// A session opened while its host can't be reached shows the transcript a visit cached,
    /// read-only: nothing is sent. The engine's reconnect puts the host's rows in its place,
    /// none of them twice.
    func testAnUnreachableSessionShowsItsCachedTranscriptUntilItReconnects() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)
        XCTAssertEqual(visit.model.messages.map(\.content), ["Hi", "Hello."])

        let wire = HermesOfflineWire(rows: [])
        wire.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertTrue(chat.model.showsOfflineCache, "the transcript shown while connecting becomes the offline state")
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])
        XCTAssertEqual(chat.model.messages.map(\.rowID), [1, 2])
        // Offline-first: the prompt queues instead of refusing; the row shows
        // at once with its clock, and nothing goes out while offline.
        let queued = await chat.model.sendMessage("Still there?")
        XCTAssertTrue(queued)
        XCTAssertNil(chat.model.sendErrorMessage)
        XCTAssertEqual(chat.model.messages.last?.content, "Still there?")
        XCTAssertEqual(chat.model.messages.last?.displayKind, TextMessageOutbox.pendingDisplayKind)
        XCTAssertFalse(wire.methods.contains("prompt.submit"))

        // The drain sends the queued prompt on the reconnect; its pending row is
        // replaced by the submit's own sent row. (The row's replacement can show
        // before the wire call completes, so the assert rides the call itself —
        // armed before the reconnect, which is what releases the drain.)
        let submitted = XCTestExpectation(description: "the drain's submit reached the host")
        wire.onPromptSubmit = { [weak submitted] in submitted?.fulfill() }
        wire.connectFailure = nil
        wire.rows = [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")]
        chat.reconnect.open()
        await waitUntil("reattached") { !chat.model.isViewingCachedData }

        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop", "Still there?"],
                       "the queued row survives the reconnect's rebuild until the drain replaces it")
        await waitUntil("the queued row is replaced by the sent one") {
            chat.model.messages.contains { $0.content == "Still there?" && $0.displayKind != TextMessageOutbox.pendingDisplayKind }
        }
        await fulfillment(of: [submitted], timeout: 5)
        XCTAssertTrue(wire.methods.contains("prompt.submit"))
    }

    /// A page whose replies the host stored two and three times shows each once, from the row
    /// it keeps, on the read and again from the cache that read wrote.
    func testAReplyTheHostStoredAgainShowsOnceOnlineAndFromTheCache() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [
            row(1, "user", "Hi"),
            row(2, "assistant", "Hello.", at: 1_790_000_002), row(3, "assistant", "Hello.", at: 1_790_000_002),
            row(4, "user", "Again"),
            row(5, "assistant", "Here.", at: 1_790_000_005, active: 0), row(6, "assistant", "Here.", at: 1_790_000_005),
            row(7, "assistant", "Here.", at: 1_790_000_005)
        ]))
        await visit.model.loadMessages(modelContext: context)
        XCTAssertEqual(visit.model.messages.map(\.content), ["Hi", "Hello.", "Again", "Here."])
        XCTAssertEqual(visit.model.messages.map(\.rowID), [1, 3, 4, 7])

        let wire = HermesOfflineWire(rows: [])
        wire.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Again", "Here."])
        XCTAssertEqual(chat.model.messages.map(\.rowID), [1, 3, 4, 7], "the cache keeps the rows the chat kept")
    }

    /// A session opening keeps its transcript empty — the loading skeleton — until the
    /// attach's first newest read puts the host's rows in their place.
    func testASessionShowsTheLoadingSkeletonWhileItConnects() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")])
        let connected = Gate()
        wire.connectGate = connected
        let chat = makeChat(wire)
        let load = Task { await chat.model.loadMessages(modelContext: context) }
        await waitUntil("the attach starts") { chat.model.isLoading }

        XCTAssertTrue(chat.model.messages.isEmpty)
        XCTAssertFalse(chat.model.isViewingCachedData)

        connected.open()
        await load.value

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop"])
        XCTAssertFalse(wire.methods.contains("prompt.submit"))
    }

    /// A routed chat's first prompt shows sent-style with the starting row from the
    /// moment its chat attaches — through `session.create` — until the submit's own
    /// row replaces the preview, never a blank transcript. The chat is already
    /// assigned: the "Choosing the right JARVIS" routing state stays off.
    func testARoutedChatsFirstPromptShowsTheRoutingRowWhileItAttaches() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        let attach = Gate()
        wire.connectGate = attach
        // The routed chat: a new session in the destination profile with its first prompt.
        let chat = makeChat(wire, target: .new(profile: "ios"))
        chat.model.queueFirstHermesPrompt("Fix my widget", notice: nil)
        let load = Task { await chat.model.loadMessages(modelContext: context) }

        // While the attach is held: the chat is starting (never routing — the
        // profile is already chosen) and the prompt shows sent-style as its
        // preview row.
        await waitUntil("the starting state shows") { chat.model.isStartingChat }
        XCTAssertFalse(chat.model.isRoutingFirstPrompt,
                       "the chat is already assigned; it is not choosing a JARVIS")
        XCTAssertFalse(chat.model.isLoading,
                       "the skeleton would cover the preview row")
        XCTAssertTrue(chat.model.messages.contains { $0.content == "Fix my widget" },
                      "the first prompt shows while its chat attaches")
        XCTAssertEqual(chat.model.messages.filter { $0.messageId == "local-firstprompt-preview" }.count, 1,
                       "the preview row carries the fixed preview id")
        XCTAssertFalse(wire.methods.contains("session.create"))

        attach.open()
        await load.value

        // The submit's own row replaces the preview; both first-send states are off.
        XCTAssertFalse(chat.model.isRoutingFirstPrompt)
        XCTAssertFalse(chat.model.isStartingChat)
        XCTAssertFalse(chat.model.messages.contains { $0.messageId == "local-firstprompt-preview" })
        XCTAssertEqual(chat.model.messages.map(\.content), ["Fix my widget"])
        XCTAssertTrue(wire.methods.contains("session.create"))
        XCTAssertTrue(wire.methods.contains("prompt.submit"))
    }

    /// A new general chat's first send shows the routing state — "Choosing the right
    /// JARVIS" — the moment Send is tapped, before and while the box's classifier
    /// answers, and never once the chat has been assigned (the routed chat starts,
    /// it does not route again).
    func testAFirstSendShowsRoutingImmediatelyWhileTheClassifierAnswers() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        let chat = makeChat(wire, target: .new(profile: "default"))
        await chat.model.loadMessages(modelContext: context)
        XCTAssertNil(chat.model.routedHermesChat)

        // Hold the classifier: the routing state must be on the instant the send
        // starts, with nothing sent to the host yet.
        let answered = Gate()
        JarvisBotRouter.testHook = { _, current in
            await answered.wait()
            return JarvisBotRoute(profile: "ios", confidence: 0.95, reason: nil, title: "iOS Builder")
        }
        defer { JarvisBotRouter.testHook = nil }

        let send = Task { await chat.model.sendMessage("Fix my widget") }
        await waitUntil("the routing state shows on send") { chat.model.isRoutingFirstPrompt }
        XCTAssertFalse(wire.methods.contains("prompt.submit"),
                       "nothing is submitted while the classifier decides")

        answered.open()
        let routed = await send.value
        XCTAssertTrue(routed)
        XCTAssertFalse(chat.model.isRoutingFirstPrompt,
                       "routing never outlives the classifier's answer")
        // The routed chat the send produced carries the prompt and the notice.
        let target = try XCTUnwrap(chat.model.routedHermesChat)
        XCTAssertEqual(target.firstPrompt, "Fix my widget")
        XCTAssertEqual(target.openingNotice, "Opened in iOS Builder")
    }

    /// Undo on "Opened in <specialist>": the box hears about it under the id it was asked with,
    /// the specialist stops, and the same message goes to a new general chat, unrouted.
    func testUndoSendsTheMessageToAGeneralChatThatIsNotRouted() async throws {
        let context = try makeContext()
        let general = makeChat(HermesOfflineWire(rows: []), target: .new(profile: "default"))
        await general.model.loadMessages(modelContext: context)
        let bridge = BridgeLog()
        let undone = expectation(description: "the box hears of the undo")
        JarvisBotRouter.testBridge = { route, body in
            bridge.calls.append((route, try JSONDecoder().decode(BotJSON.self, from: body)))
            if route == "route/undo" { undone.fulfill() }
            return (200, Data(#"{"profile": "ios", "confidence": 0.95, "reason": null, "title": "iOS Builder"}"#.utf8))
        }
        defer { JarvisBotRouter.testBridge = nil }
        _ = await general.model.sendMessage("Fix my widget")
        let routed = try XCTUnwrap(general.model.routedHermesChat)
        XCTAssertEqual(routed.routeChatID, bridge.calls.first?.1["chat_id"].text)
        XCTAssertEqual(bridge.calls.first?.1["attachments"], .bool(false))

        let wire = HermesOfflineWire(rows: [])
        let specialist = makeChat(wire, target: routed.target)
        specialist.model.queueFirstHermesPrompt(routed.firstPrompt, notice: routed.openingNotice, routeChatID: routed.routeChatID)
        await specialist.model.loadMessages(modelContext: context)
        let undo = try XCTUnwrap(specialist.model.routeUndo)
        XCTAssertEqual(specialist.model.messages.first { $0.messageId == undo.noticeID }?.content, "Opened in iOS Builder")

        await specialist.model.undoRoute()
        await fulfillment(of: [undone], timeout: 5)
        XCTAssertEqual(bridge.calls.map(\.0), ["route", "route/undo"])
        XCTAssertEqual(bridge.calls.last?.1["chat_id"].text, routed.routeChatID)
        XCTAssertTrue(wire.methods.contains("session.interrupt"), "the specialist stops")
        XCTAssertNil(specialist.model.routeUndo)
        let back = try XCTUnwrap(specialist.model.routedHermesChat)
        XCTAssertEqual(back.target, .new(profile: "default"))
        XCTAssertEqual(back.firstPrompt, "Fix my widget")
        XCTAssertNil(back.routeChatID)

        let again = HermesOfflineWire(rows: [])
        let chat = makeChat(again, target: back.target)
        chat.model.queueFirstHermesPrompt(back.firstPrompt, notice: back.openingNotice, routeChatID: back.routeChatID)
        await chat.model.loadMessages(modelContext: context)
        XCTAssertTrue(again.methods.contains("prompt.submit"))
        XCTAssertEqual(bridge.calls.count, 2, "the box is not asked again")
    }

    /// Anything more sent in the specialist's chat settles the move: Undo is gone.
    func testUndoLeavesWithTheNextMessage() async throws {
        let context = try makeContext()
        let chat = makeChat(HermesOfflineWire(rows: []), target: .new(profile: "ios"))
        chat.model.queueFirstHermesPrompt("Fix my widget", notice: "Opened in iOS Builder", routeChatID: "c1")
        await chat.model.loadMessages(modelContext: context)
        XCTAssertNotNil(chat.model.routeUndo)
        _ = await chat.model.sendMessage("And its icon")
        XCTAssertNil(chat.model.routeUndo)
    }

    /// "Continue with <specialist>": the box gets this chat's stored key, the role and the brief,
    /// and its seed is the new chat's first message. This chat keeps a note and sends nothing.
    func testContinueOpensTheSpecialistWithTheBoxsSeed() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        let bridge = BridgeLog()
        JarvisBotRouter.testBridge = { route, body in
            bridge.calls.append((route, try JSONDecoder().decode(BotJSON.self, from: body)))
            return (200, Data(#"{"profile": "ios", "title": "iOS Builder", "seed_message": "Continue here."}"#.utf8))
        }
        defer { JarvisBotRouter.testBridge = nil }

        let done = await chat.model.continueInSpecialist(continuation)
        XCTAssertTrue(done)
        XCTAssertEqual(bridge.calls.map(\.0), ["continue"])
        XCTAssertEqual(bridge.calls.first?.1, .object(["chat_id": .string("tip"), "to_role": .string("ios"),
                                                       "brief": .string("Fix the widget")]))
        let opened = try XCTUnwrap(chat.model.continuedHermesChat)
        XCTAssertEqual(opened.target, .new(profile: "ios"))
        XCTAssertEqual(opened.firstPrompt, "Continue here.")
        XCTAssertEqual(chat.model.messages.last?.content, "Continued in iOS Builder")
        XCTAssertFalse(wire.methods.contains("prompt.submit"))
    }

    /// A box that cannot continue a chat gets the button's label as the next message, as today;
    /// one that fails leaves the button to tap again.
    func testContinueOnABoxThatCannotSendsTheLabel() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        defer { JarvisBotRouter.testBridge = nil }

        JarvisBotRouter.testBridge = { _, _ in (500, Data()) }
        let failed = await chat.model.continueInSpecialist(continuation)
        XCTAssertFalse(failed)
        XCTAssertNotNil(chat.model.sendErrorMessage)
        XCTAssertFalse(wire.methods.contains("prompt.submit"))

        JarvisBotRouter.testBridge = { _, _ in (404, Data()) }
        let sent = await chat.model.continueInSpecialist(continuation)
        XCTAssertTrue(sent)
        XCTAssertNil(chat.model.continuedHermesChat)
        XCTAssertEqual(chat.model.messages.last?.content, "Continue with iOS Builder")
    }

    private var continuation: RichContinuation.Request {
        RichContinuation.Request(role: "ios", label: "Continue with iOS Builder", brief: "Fix the widget")
    }

    @MainActor private final class BridgeLog {
        var calls: [(String, BotJSON)] = []
    }

    /// A silent box keeps the routing state up for the whole wait, then the send
    /// proceeds in place: the state never outlives the routing window.
    func testASilentClassifierShowsRoutingUntilTheSendProceeds() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        let chat = makeChat(wire, target: .new(profile: "default"))
        await chat.model.loadMessages(modelContext: context)

        let answered = Gate()
        JarvisBotRouter.testHook = { _, _ in
            await answered.wait()
            return nil
        }
        defer { JarvisBotRouter.testHook = nil }

        let send = Task { await chat.model.sendMessage("Fix my widget") }
        await waitUntil("the routing state shows on send") { chat.model.isRoutingFirstPrompt }
        answered.open()
        let sent = await send.value
        XCTAssertTrue(sent)
        XCTAssertNil(chat.model.routedHermesChat)
        XCTAssertFalse(chat.model.isRoutingFirstPrompt)
        XCTAssertTrue(wire.methods.contains("prompt.submit"))
    }

    /// A voice note that opens a general chat is its first message: once transcribed it asks
    /// the box which Bot should own it, with its words and not the 🎤 marker, and the Bot's
    /// chat carries the transcript. Nothing is sent here, the note leaves this chat's queue
    /// and its row, and the clip stays on the phone for the Bot chat's bubble.
    func testAVoiceNoteThatOpensAGeneralChatIsRoutedToItsBot() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        let chat = makeChat(wire, target: .new(profile: "default"))
        await chat.model.loadMessages(modelContext: context)
        VoiceNoteOutbox.shared.removeAll()
        let asked = RouteLog()
        JarvisBotRouter.testHook = { text, _ in
            asked.texts.append(text)
            return JarvisBotRoute(profile: "ios", confidence: 0.95, reason: nil, title: "iOS Builder")
        }
        defer { JarvisBotRouter.testHook = nil }
        let audio = Data("m4a bytes".utf8)
        let prompt = "🎤 Add a shortcut for the action button"
        defer { VoiceNoteLocalStore.shared.remove(forMessageText: prompt) }

        let sent = await chat.model.sendVoiceNote(
            audioData: audio, filename: "voice-note-ab12cd34.m4a",
            transcriber: { _, _ in
                TranscribeResponse(ok: true, transcript: "Add a shortcut for the action button", error: nil)
            }
        )

        XCTAssertTrue(sent)
        XCTAssertEqual(asked.texts, ["Add a shortcut for the action button"])
        let routed = try XCTUnwrap(chat.model.routedHermesChat)
        XCTAssertEqual(routed.target, .new(profile: "ios"))
        XCTAssertEqual(routed.firstPrompt, prompt)
        XCTAssertFalse(wire.methods.contains("prompt.submit"), "the Bot's chat sends it, not this one")
        XCTAssertFalse(chat.model.messages.contains { $0.messageId?.hasPrefix(VoiceNoteOutbox.pendingMessagePrefix) == true },
                       "the note's row left with it")
        XCTAssertEqual(VoiceNoteLocalStore.shared.audio(forMessageText: prompt), audio,
                       "the clip is still on the phone for the Bot chat's bubble")

        // The note left this chat's queue: a later drain sends nothing here.
        await chat.model.drainVoiceNoteOutbox()
        XCTAssertFalse(wire.methods.contains("prompt.submit"))
    }

    /// A voice note in a chat that has started is sent where it was recorded: the box is
    /// never asked, as for a typed message.
    func testAVoiceNoteInAStartedChatIsSentWhereItWasRecorded() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        VoiceNoteOutbox.shared.removeAll()
        let asked = RouteLog()
        JarvisBotRouter.testHook = { text, _ in
            asked.texts.append(text)
            return JarvisBotRoute(profile: "ios", confidence: 0.95, reason: nil, title: "iOS Builder")
        }
        defer { JarvisBotRouter.testHook = nil }
        defer { VoiceNoteLocalStore.shared.remove(forMessageText: "🎤 And one more thing") }

        let sent = await chat.model.sendVoiceNote(
            audioData: Data("m4a bytes".utf8), filename: "voice-note-cd34ef56.m4a",
            transcriber: { _, _ in TranscribeResponse(ok: true, transcript: "And one more thing", error: nil) }
        )

        XCTAssertTrue(sent)
        XCTAssertEqual(asked.texts, [])
        XCTAssertNil(chat.model.routedHermesChat)
        XCTAssertTrue(wire.methods.contains("prompt.submit"))
    }

    /// A routed chat whose host is unreachable keeps its first prompt: it becomes a
    /// queued row — the outbox owns it — with the chat's opening notice above it.
    func testARoutedChatsFirstPromptQueuesWhenTheHostIsUnreachable() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        wire.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(wire, target: .new(profile: "ios"))
        chat.model.queueFirstHermesPrompt("Fix my widget", notice: "Opened in iOS Builder")

        await chat.model.loadMessages(modelContext: context)

        // The attach failed; the prompt did not leave with it.
        XCTAssertTrue(chat.model.messages.contains { $0.content == "Opened in iOS Builder" },
                      "the opening notice shows")
        let queued = try XCTUnwrap(chat.model.messages.first { $0.content == "Fix my widget" })
        XCTAssertEqual(queued.displayKind, TextMessageOutbox.pendingDisplayKind)
        XCTAssertFalse(wire.methods.contains("prompt.submit"))
    }

    /// A send whose socket write the host refused while the engine still read connected
    /// queues instead of bouncing the draft (#508's refused-write shape): the prompt never
    /// went out, so the outbox owns it and the drain sends it on the next connect.
    func testARefusedWriteQueuesInsteadOfKeepingTheDraft() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        // The engine reads connected; the write itself refuses.
        wire.promptFailure = URLError(.networkConnectionLost)
        let sent = await chat.model.sendMessage("Automated QA ping")

        XCTAssertTrue(sent, "the prompt is queued, not bounced")
        XCTAssertNil(chat.model.sendErrorMessage)
        let queued = try XCTUnwrap(chat.model.messages.last { $0.content == "Automated QA ping" })
        XCTAssertEqual(queued.displayKind, TextMessageOutbox.pendingDisplayKind,
                       "the queued row shows in place of the optimistic one")
        XCTAssertFalse(wire.methods.contains("prompt.submit"), "nothing went out")
    }

    /// A transcript replace that lands while a send awaits the host must not drop its
    /// optimistic row (#508's wipe shape): the row is this phone's until the submit
    /// itself settles it — here by refusing, which queues the prompt.
    func testATranscriptReplaceKeepsAnInFlightPromptRow() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        let submit = Gate()
        wire.promptGate = submit
        wire.promptFailure = URLError(.networkConnectionLost)
        let send = Task { await chat.model.sendMessage("Automated QA ping") }

        // The optimistic row is in while the write hangs; a rebuild's replace lands.
        await waitUntil("the optimistic row shows") {
            chat.model.messages.contains { $0.content == "Automated QA ping" }
        }
        chat.model.hermesReplaceTranscript(HermesChatTranscript(
            messages: chat.model.messages.filter { $0.content != "Automated QA ping" },
            toolCallGroups: [], reasoningGroups: [], compaction: nil))
        XCTAssertTrue(chat.model.messages.contains { $0.content == "Automated QA ping" },
                      "the in-flight prompt row survives the replace")

        submit.open()
        let sent = await send.value
        XCTAssertTrue(sent, "the refused write queues the prompt")
        XCTAssertEqual(chat.model.messages.last?.content, "Automated QA ping")
        XCTAssertEqual(chat.model.messages.last?.displayKind, TextMessageOutbox.pendingDisplayKind)
    }

    /// A queued prompt's row survives a transcript replace: until the connect's drain
    /// sends it, the row is the only place the prompt shows.
    func testATranscriptReplaceKeepsAQueuedPromptRow() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")])
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertTrue(chat.model.enqueuePendingText("Automated QA ping"))
        chat.model.hermesReplaceTranscript(HermesChatTranscript(
            messages: chat.model.messages.filter { $0.content != "Automated QA ping" },
            toolCallGroups: [], reasoningGroups: [], compaction: nil))
        let queued = try XCTUnwrap(chat.model.messages.last { $0.content == "Automated QA ping" },
                                   "the queued row is restored after the replace")
        XCTAssertEqual(queued.displayKind, TextMessageOutbox.pendingDisplayKind)
    }

    /// `ChatView` asks for its first load before its appearance completes; a Hermes chat
    /// keeps the skeleton until the attach's rows arrive.
    func testASessionKeepsTheSkeletonBeforeItsAppearanceCompletes() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")])
        let chat = makeChat(wire)
        chat.model.prepareInitialMessageLoad(modelContext: context)

        XCTAssertTrue(chat.model.messages.isEmpty)
        XCTAssertEqual(wire.methods, [])

        await chat.model.loadMessages(modelContext: context, usesInitialPrefetch: true)

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop"])
    }

    /// A running turn whose first history read fails (a 500) while its reply streams keeps that
    /// reply: the copy shown while connecting goes, and the deltas still land in the reply's row.
    func testAFailedFirstHistoryReadKeepsTheRunningReply() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [])
        wire.running = true
        wire.messagesFailure = BotFailure.rejected(500)
        // The reply's first delta lands while the attach reads the history, so the engine holds it.
        wire.onRead = { [weak wire] in
            wire?.onRead = nil
            wire?.onEvent?(Self.delta(1, "Working"))
        }
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        XCTAssertEqual(chat.model.messages.map(\.messageId), [chat.model.streamingAssistantMessageID],
                       "the reply's row is the only one, and still streaming")
        XCTAssertNotNil(chat.model.errorMessage)
        wire.onEvent?(Self.delta(2, " on it"))
        await waitUntil("the reply streams") { chat.model.messages.last?.content == "Working on it" }

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Working on it"])
    }

    /// An attach that fails after the host named the session's runtime, here as its replay is
    /// read, shows the cached transcript. The next attach, on the same runtime, still reads the
    /// host's rows in its place.
    func testAnAttachThatFailsMidwayStillReadsTheHostsRowsOnReconnect() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")])
        wire.replayFailure = BotFailure.transport
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])

        wire.replayFailure = nil
        chat.reconnect.open()
        await waitUntil("reattached") { !chat.model.isViewingCachedData }

        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop"])
    }

    /// A reattach whose history read fails keeps the cached transcript, read-only, and says why;
    /// the chat's retry puts the host's rows in its place.
    func testAFailedHistoryReadKeepsTheCachedTranscriptUntilARetry() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")])
        wire.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)
        XCTAssertTrue(chat.model.isViewingCachedData)

        wire.connectFailure = nil
        wire.messagesFailure = BotFailure.rejected(502)
        chat.reconnect.open()
        await waitUntil("reattached") { chat.model.errorMessage != nil }

        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])

        wire.messagesFailure = nil
        await chat.model.loadMessages(modelContext: context)

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop"])
    }

    /// The exchange an undo removed, here on another client, leaves the cached transcript at the
    /// next visit's newest read, though that read's row ids all sit below it.
    func testAVisitAfterAnUndoDropsTheUndoneRows() async throws {
        let context = try makeContext()
        let rows = [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Undo me"), row(4, "assistant", "Undone.")]
        let visit = makeChat(HermesOfflineWire(rows: rows))
        await visit.model.loadMessages(modelContext: context)
        let afterUndo = makeChat(HermesOfflineWire(rows: Array(rows.prefix(2))))
        await afterUndo.model.loadMessages(modelContext: context)

        XCTAssertEqual(try CacheStore.cachedHermesMessages(serverURL: server, profile: "default", lineageRoot: "tip",
                                                           in: context, limit: 10).map(\.content), ["Hi", "Hello."])
    }

    /// A host that answered and refused leaves the cache alone: the chat says why instead.
    func testARefusalShowsNoCachedTranscript() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [])
        wire.connectFailure = BotFailure.rejected(401)
        let chat = makeChat(wire)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages, [])
        XCTAssertEqual(chat.model.errorMessage, "Hermes didn't accept the username or password.")
    }

    /// A legacy compression chain's transcript is cached under the lineage root its list row
    /// names, though the chat opens by the tip.
    func testAChainsTranscriptIsCachedUnderItsLineageRoot() async throws {
        let context = try makeContext()
        try CacheStore.cacheHermesSessions([HermesSessionRow(id: "tip", lineageRootID: "root").summary(in: "default")],
                                           profile: "default", reachedEnd: true, serverURL: server, in: context)
        let chat = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]))
        await chat.model.loadMessages(modelContext: context)

        XCTAssertEqual(try CacheStore.cachedHermesMessages(serverURL: server, profile: "default", lineageRoot: "root",
                                                           in: context, limit: 10).map(\.content), ["Hi"])
        XCTAssertEqual(try CacheStore.cachedHermesMessages(serverURL: server, profile: "default", lineageRoot: "tip",
                                                           in: context, limit: 10), [])
    }

    /// A chat a session link opened (#1176) caches under the lineage root the link's lookup
    /// found, though no cached row names it yet, so its list row later reads the same copy.
    func testALinkedChainsTranscriptIsCachedUnderTheRootItsLookupFound() async throws {
        let context = try makeContext()
        let chat = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), lineageRoot: "root")
        await chat.model.loadMessages(modelContext: context)

        XCTAssertEqual(try CacheStore.cachedHermesMessages(serverURL: server, profile: "default", lineageRoot: "root",
                                                           in: context, limit: 10).map(\.content), ["Hi"])
        XCTAssertEqual(try CacheStore.cachedHermesMessages(serverURL: server, profile: "default", lineageRoot: "tip",
                                                           in: context, limit: 10), [])
    }

    /// All Profiles (#709) caches each Profile's rows under its own Profile and, with the host
    /// unreachable, shows every Profile's.
    func testAllProfilesShowsEveryProfilesCachedRowsOffline() async throws {
        let context = try makeContext()
        HermesProfilePreference.saveShowsAllProfiles(true, for: server, in: defaults)
        let online = HermesSessionListWire()
        online.pages = ["default": [0: HermesSessionPage(rows: [HermesSessionRow(id: "d", lastActive: 1)])],
                        "research": [0: HermesSessionPage(rows: [HermesSessionRow(id: "r", lastActive: 2)])]]
        await makeList(online).openHermes(modelContext: context)
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: "research", in: context).map(\.sessionId), ["r"])

        // The home's list starts without a Profile, which only the host settles.
        let wire = HermesSessionListWire()
        wire.connectFailure = URLError(.cannotConnectToHost)
        let list = makeList(wire, profile: nil)
        await list.openHermes(modelContext: context)

        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertEqual(list.visibleSessions(searchText: "", selectedProjectID: nil).map { "\($0.sessionId!)@\($0.profile!)" },
                       ["r@research", "d@default"])
    }

    /// The home's list, opened offline without a Profile, shows the server's pick's cached rows.
    func testAListWithoutAProfileShowsThePicksCachedRowsOffline() async throws {
        let context = try makeContext()
        let online = HermesSessionListWire()
        online.pages = ["research": [0: HermesSessionPage(rows: [HermesSessionRow(id: "r", lastActive: 2)])]]
        await makeList(online, profile: "research").openHermes(modelContext: context)
        HermesProfilePreference.save("research", for: server, in: defaults)

        let wire = HermesSessionListWire()
        wire.connectFailure = URLError(.cannotConnectToHost)
        let list = makeList(wire, profile: nil)
        await list.openHermes(modelContext: context)

        XCTAssertTrue(list.isViewingCachedData)
        XCTAssertEqual(list.sessions.map(\.sessionId), ["r"])
        XCTAssertEqual(list.hermesProfile, "research", "its rows open, and New Session starts, in the pick")
    }

    // MARK: A bot's Bot Chat

    /// A Bot Chat's transcript is cached under its canonical root, which a compaction that moved
    /// its stored key leaves in place, and never joins the Sessions list's cache. The next open
    /// keeps the loading skeleton until the attach's first newest read puts the host's rows in
    /// their place.
    func testABotChatKeepsTheLoadingSkeletonUntilTheAttachReads() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                             target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)
        XCTAssertEqual(visit.model.messages.map(\.content), ["Hi", "Hello."])
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: nil, in: context), [])

        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello."), row(3, "user", "Sent from Desktop")])
        wire.tip = "compacted"
        let connected = Gate()
        wire.connectGate = connected
        let chat = makeChat(wire, target: .canonicalChat(profile: "default"))
        let load = Task { await chat.model.loadMessages(modelContext: context) }
        await waitUntil("the attach starts") { chat.model.isLoading }

        XCTAssertTrue(chat.model.messages.isEmpty)
        XCTAssertFalse(chat.model.isViewingCachedData)

        connected.open()
        await load.value

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello.", "Sent from Desktop"])
    }

    /// `ChatView` reconnects as it appears, before its first load: the attach that reconnect
    /// starts still caches what it reads, so the next visit offline shows it.
    func testAnAttachBeforeTheFirstLoadStillCachesWhatItReads() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                             target: .canonicalChat(profile: "default"))
        await visit.model.reconnectStreamIfNeeded(modelContext: context)
        await visit.model.loadMessages(modelContext: context)
        XCTAssertEqual(visit.model.messages.map(\.content), ["Hi", "Hello."])

        XCTAssertEqual(try botChatMessages(in: context), ["Hi", "Hello."])
    }

    /// An attach `ChatView` started as it appeared that the host refused (401) before the cached
    /// transcript showed has had its answer: the copy shows as the offline state, with the
    /// reconnect line, not as one held while the chat connects.
    func testABotChatRefusedBeforeItsCacheShowsShowsItOffline() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [])
        wire.connectFailure = BotFailure.rejected(401)
        let chat = makeChat(wire, target: .canonicalChat(profile: "default"))
        await chat.model.reconnectStreamIfNeeded(modelContext: context)
        chat.model.prepareInitialMessageLoad(modelContext: context)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi"])
        XCTAssertTrue(chat.model.showsOfflineCache)
    }

    /// A Bot Chat whose attach connected before the cache could show, but whose history read
    /// failed, keeps its cached copy as the offline state rather than an empty screen (#1144).
    func testABotChatAttachedBeforeItsCacheShowsKeepsItWhenHistoryFails() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [])
        wire.messagesFailure = BotFailure.rejected(500)
        let chat = makeChat(wire, target: .canonicalChat(profile: "default"))
        await chat.model.reconnectStreamIfNeeded(modelContext: context)
        chat.model.prepareInitialMessageLoad(modelContext: context)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi"])
        XCTAssertTrue(chat.model.showsOfflineCache)
    }

    /// Two servers never share a Bot Chat's cache, even for the same connection and Profile: an
    /// unreachable host shows only its own server's copy.
    func testABotChatsCacheStaysWithItsServer() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let elsewhere = HermesOfflineWire(rows: [])
        elsewhere.connectFailure = URLError(.cannotConnectToHost)
        let other = makeChat(elsewhere, target: .canonicalChat(profile: "default"), server: URL(string: "https://other.example")!)
        await other.model.loadMessages(modelContext: context)
        XCTAssertFalse(other.model.isViewingCachedData)
        XCTAssertEqual(other.model.messages, [])

        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let same = makeChat(offline, target: .canonicalChat(profile: "default"))
        await same.model.loadMessages(modelContext: context)
        XCTAssertTrue(same.model.isViewingCachedData)
        XCTAssertEqual(same.model.messages.map(\.content), ["Hi"])
    }

    /// Every bot route opens the chat the inbox's selection names (#1146), and it shows the bot's
    /// cached transcript while the host is unreachable (#628): an inbox row naming no root, and a
    /// link naming the cached one. A link naming a root the bot has since replaced shows none of
    /// the new chat's transcript.
    func testEveryBotRouteShowsItsBotChatsCachedTranscriptOffline() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                             target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let bot = try XCTUnwrap(BotProfile(.object(["name": .string("default")])))
        let destination = BotDestination(server: server, connectionID: connection.id, profile: "default", conversation: "root")
        var linked = BotInboxSelection()
        linked.open(destination, connection: connection, profiles: [bot])
        for selection in [BotInboxSelection(profile: bot), linked] {
            let opened = try XCTUnwrap(selection.chat(server: server, connection: connection))
            let offline = HermesOfflineWire(rows: [])
            offline.connectFailure = URLError(.cannotConnectToHost)
            let chat = makeChat(offline, target: opened.target, linkedRoot: opened.linkedRoot)
            await chat.model.loadMessages(modelContext: context)
            XCTAssertTrue(chat.model.isViewingCachedData)
            XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])
        }

        var replaced = BotInboxSelection()
        replaced.open(BotDestination(server: server, connectionID: connection.id, profile: "default", conversation: "old-root"),
                      connection: connection, profiles: [bot])
        let opened = try XCTUnwrap(replaced.chat(server: server, connection: connection))
        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(offline, target: opened.target, linkedRoot: opened.linkedRoot)
        await chat.model.loadMessages(modelContext: context)
        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages, [])
    }

    /// An attach that finds another canonical root, a Bot Chat made again, discards the cached
    /// copy it showed, though its history read then fails.
    func testANewCanonicalRootDiscardsTheCachedTranscript() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let wire = HermesOfflineWire(rows: [])
        wire.canonicalRoot = "remade"
        wire.messagesFailure = BotFailure.rejected(502)
        let connected = Gate()
        wire.connectGate = connected
        let chat = makeChat(wire, target: .canonicalChat(profile: "default"))
        let load = Task { await chat.model.loadMessages(modelContext: context) }
        await waitUntil("the attach starts") { chat.model.isLoading }
        connected.open()
        await load.value

        XCTAssertFalse(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages, [])
        XCTAssertNotNil(chat.model.errorMessage)
    }

    /// An archived Bot Chat opens by its key, and offline shows the transcript its bot's Bot Chat
    /// cached, with nothing cached under that key.
    func testAnArchivedBotChatShowsItsBotsCachedTranscriptOffline() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                             target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let archived = HermesSessionRow(id: "tip", title: HermesCall.botChatTitle, archived: true, hidden: true, lineageRootID: "root")
        let opened = try XCTUnwrap(archived.summary(in: "default").hermesChat(on: server, connection: connection, listedIn: "default"))
        XCTAssertEqual(opened.target, .session(profile: "default", key: "tip"))
        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(offline, target: opened.target, botChatRoot: opened.botChatRoot)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])
    }

    /// A legacy compressed Bot Chat lists under its tip's "Bot Chat (continued)" title, keeping
    /// its root's hidden flag and naming the root as `_lineage_root_id`; it shares the bot's
    /// cache too. A hidden chain under any other title stays on its own scope.
    func testAnArchivedContinuedBotChatShowsItsBotsCachedTranscriptOffline() async throws {
        let context = try makeContext()
        let visit = makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                             target: .canonicalChat(profile: "default"))
        await visit.model.loadMessages(modelContext: context)

        let archived = HermesSessionRow(id: "tip", title: "Bot Chat (continued)", archived: true, hidden: true, lineageRootID: "root")
        let opened = try XCTUnwrap(archived.summary(in: "default").hermesChat(on: server, connection: connection, listedIn: "default"))
        XCTAssertEqual(opened.target, .session(profile: "default", key: "tip"))
        XCTAssertEqual(opened.botChatRoot, "root")
        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let chat = makeChat(offline, target: opened.target, botChatRoot: opened.botChatRoot)
        await chat.model.loadMessages(modelContext: context)

        XCTAssertTrue(chat.model.isViewingCachedData)
        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi", "Hello."])

        let other = HermesSessionRow(id: "tip", title: "Notes (continued)", archived: true, hidden: true, lineageRootID: "root")
        XCTAssertNil(other.summary(in: "default").hermesChat(on: server, connection: connection, listedIn: "default")?.botChatRoot)
    }

    /// An older archived Bot Chat visited online keeps its own copy: the bot's Bot Chat still
    /// previews its canonical root offline, and its next attach leaves the archive's copy.
    func testAnOlderArchivedBotChatNeitherPreviewsForNorGoesWithItsBot() async throws {
        let context = try makeContext()
        await makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                       target: .canonicalChat(profile: "default")).model.loadMessages(modelContext: context)
        await makeChat(HermesOfflineWire(rows: [row(1, "user", "Old question"), row(2, "assistant", "Old answer.")]),
                       target: .session(profile: "default", key: "old-tip"), botChatRoot: "old")
            .model.loadMessages(modelContext: context)

        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let bot = makeChat(offline, target: .canonicalChat(profile: "default"))
        await bot.model.loadMessages(modelContext: context)
        XCTAssertTrue(bot.model.isViewingCachedData)
        XCTAssertEqual(bot.model.messages.map(\.content), ["Hi", "Hello."])

        await makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                       target: .canonicalChat(profile: "default")).model.loadMessages(modelContext: context)
        let archivedOffline = HermesOfflineWire(rows: [])
        archivedOffline.connectFailure = URLError(.cannotConnectToHost)
        let archived = makeChat(archivedOffline, target: .session(profile: "default", key: "old-tip"), botChatRoot: "old")
        await archived.model.loadMessages(modelContext: context)
        XCTAssertTrue(archived.model.isViewingCachedData)
        XCTAssertEqual(archived.model.messages.map(\.content), ["Old question", "Old answer."])
    }

    /// An archived Bot Chat whose newest read finds its exchange undone shows nothing offline,
    /// not the bot's older copy of the same root.
    func testAnArchivedBotChatsEmptyReadDropsItsBotsCopyOfTheUndoneRows() async throws {
        let context = try makeContext()
        await makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi"), row(2, "assistant", "Hello.")]),
                       target: .canonicalChat(profile: "default")).model.loadMessages(modelContext: context)
        let undone = makeChat(HermesOfflineWire(rows: []), target: .session(profile: "default", key: "tip"), botChatRoot: "root")
        await undone.model.loadMessages(modelContext: context)
        XCTAssertEqual(undone.model.messages, [])

        let offline = HermesOfflineWire(rows: [])
        offline.connectFailure = URLError(.cannotConnectToHost)
        let archived = makeChat(offline, target: .session(profile: "default", key: "tip"), botChatRoot: "root")
        await archived.model.loadMessages(modelContext: context)
        XCTAssertFalse(archived.model.isViewingCachedData)
        XCTAssertEqual(archived.model.messages, [])
    }

    /// A clear while a Bot Chat's read is out leaves the cache empty when the read lands; the
    /// next attach caches again.
    func testAReadUnderWayDuringAClearLeavesTheCacheEmpty() async throws {
        let context = try makeContext()
        let wire = HermesOfflineWire(rows: [row(1, "user", "Hi")])
        let read = Gate()
        wire.messagesGate = read
        let asked = expectation(description: "the history read is out")
        asked.assertForOverFulfill = false
        wire.onRead = { asked.fulfill() }
        let chat = makeChat(wire, target: .canonicalChat(profile: "default"))
        let load = Task { await chat.model.loadMessages(modelContext: context) }
        await fulfillment(of: [asked], timeout: 5)
        try CacheStore.clearCache(for: server, in: context)
        read.open()
        await load.value

        XCTAssertEqual(chat.model.messages.map(\.content), ["Hi"])
        XCTAssertEqual(try botChatMessages(in: context), [])

        await makeChat(HermesOfflineWire(rows: [row(1, "user", "Hi")]), target: .canonicalChat(profile: "default"))
            .model.loadMessages(modelContext: context)
        XCTAssertEqual(try botChatMessages(in: context), ["Hi"])
    }

    // MARK: Fixture

    /// The cached transcript of `default`'s Bot Chat at root `root`.
    private func botChatMessages(in context: ModelContext) throws -> [String?] {
        try CacheStore.cachedHermesMessages(serverURL: server, scope: CacheStore.hermesBotChatScope(connectionID: connection.id,
                                            profile: "default", root: "root"), in: context, limit: 100).map(\.content)
    }

    private func makeContext() throws -> ModelContext {
        ModelContext(try ModelContainer(for: CachedSession.self, CachedMessage.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    private func makeList(_ wire: HermesSessionListWire, profile: String? = "default") -> SessionListViewModel {
        SessionListViewModel(server: server, unreadStore: SessionUnreadStore(defaults: defaults), hermes: HermesSessionListSource(
            connection: connection, profile: profile, makeWire: { _ in wire }, preferences: defaults,
            changeDebounce: .zero, statusPollInterval: .seconds(3600), reconnectDelays: [.seconds(3600)]
        ))
    }

    private struct Chat {
        let model: ChatViewModel
        /// Holds the engine's reconnect until opened.
        let reconnect: Gate
    }

    /// A chat on `target`, session `tip` in `default` unless given, over `wire`; an archived Bot
    /// Chat's with `botChatRoot`, a bot link's with `linkedRoot`, a session link's with the
    /// `lineageRoot` its lookup found.
    private func makeChat(_ wire: HermesOfflineWire, target: ConversationTarget = .session(profile: "default", key: "tip"),
                          server: URL? = nil, botChatRoot: String? = nil, linkedRoot: String? = nil,
                          lineageRoot: String? = nil) -> Chat {
        let gate = Gate()
        let server = server ?? self.server
        let engine = HermesConversation(server: server, connection: connection, target: target, linkedRoot: linkedRoot,
                                        wire: wire, reconnectDelay: { _ in await gate.wait() })
        let model = ChatViewModel(
            session: SessionSummary(profile: "default"), server: server, streamingScrollCoalescingDelayNanoseconds: 0,
            draftStore: ChatDraftStore(persistence: BotMemoryDrafts(), debounceDuration: .seconds(60)),
            textOutbox: TextMessageOutbox(url: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent("outbox.json")),
            localPendingChats: LocalPendingChatRegistry(url: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent("chats.json")),
            backend: .hermes(HermesChatTurnCoordinator(engine: engine, isNetworkAvailable: { true }))
        )
        model.hermesBotChatRoot = botChatRoot
        model.hermesLineageRoot = lineageRoot
        return Chat(model: model, reconnect: gate)
    }

    /// One display row as `GET /api/sessions/{id}/messages` returns it: live and dated by its
    /// id, unless it is a copy the host stored again, archived (`active` 0) or dated alike.
    private func row(_ id: Int, _ role: String, _ content: String, at timestamp: Double? = nil, active: Int = 1) -> BotJSON {
        .object(["id": .number(Double(id)), "session_id": .string("tip"), "role": .string(role), "content": .string(content),
                 "timestamp": .number(timestamp ?? 1_790_000_000 + Double(id)), "active": .number(Double(active)),
                 "compacted": .number(active == 1 ? 0 : 1),
                 "tool_call_id": .null, "tool_calls": .null, "display_kind": .null, "display_metadata": .null])
    }

    /// A `message.delta` on the session's runtime.
    private static func delta(_ seq: Int, _ text: String) -> BotJSON {
        .object(["session_id": .string("runtime"), "seq": .number(Double(seq)), "type": .string("message.delta"),
                 "payload": .object(["text": .string(text)])])
    }

    /// Waits on observation, never a clock, and fails once nothing it reads changes for 5 s.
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

/// What the box's router was asked, for a test that stands in for it.
@MainActor private final class RouteLog {
    var texts: [String] = []
}

/// Holds a wait until `open()`, then lets every wait through.
@MainActor private final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// A Hermes host for one session, `tip` in `default`, idle unless `running`: its attach calls and its newest
/// transcript page. As the Profile's Bot Chat, its lookup finds `canonicalRoot` at `tip`.
/// `connectFailure` stands for a host it can't reach, or one that refuses; `connectGate` holds
/// the connect until opened; `replayFailure` stands for a socket lost once the host named the
/// runtime, `messagesFailure` for a transcript read that fails. `onRead` reports each transcript
/// read, which `messagesGate` holds until opened. `running` makes its snapshot report a turn.
@MainActor private final class HermesOfflineWire: BotTransport {
    var replayEpoch: String? = "epoch"
    var onEvent: ((BotJSON) -> Void)?
    var onDisconnect: ((Error) -> Void)?
    var canonicalRoot = "root"
    var tip = "tip"
    var connectGate: Gate?
    var connectFailure: Error?
    var replayFailure: Error?
    var messagesFailure: Error?
    var messagesGate: Gate?
    var onRead: (() -> Void)?
    var running = false
    /// Refuses `prompt.submit` before its socket write, as a stalled host does to a
    /// write that never left the phone: the engine stays connected, the prompt never went.
    var promptFailure: Error?
    /// Holds `prompt.submit` until opened, before `promptFailure` decides its result.
    var promptGate: Gate?
    /// Reports each `prompt.submit` that reached the host, before its reply.
    var onPromptSubmit: (() -> Void)?
    var rows: [BotJSON]
    private(set) var methods: [String] = []

    init(rows: [BotJSON]) { self.rows = rows }

    func connect() async throws {
        await connectGate?.wait()
        if let connectFailure { throw connectFailure }
    }

    func close() {}

    func call(_ call: HermesCall, validateDispatch: (() throws -> Void)?) async throws -> BotJSON {
        if call.method == "prompt.submit" {
            await promptGate?.wait()
            if let promptFailure { throw promptFailure }
        }
        try validateDispatch?()
        if call.method == "prompt.submit" { onPromptSubmit?() }
        methods.append(call.method)
        switch call.method {
        case "session.list":
            return .object(["sessions": .array([.object(["id": .string(canonicalRoot), "resolved_id": .string(tip)])])])
        case "session.resume":
            return .object(["session_id": .string("runtime"), "session_key": .string(tip), "running": .bool(running),
                            "messages": .array([]), "info": .object(["profile_name": .string("default")])])
        case "session.events.since":
            if let replayFailure { throw replayFailure }
            return BotFixtureWire.replay(latest: 0)
        case "prompt.submit":
            return .object(["status": .string("streaming")])
        case "session.interrupt":
            return .object(["status": .string("interrupted")])
        case "session.create":
            return .object(["stored_session_id": .string(tip), "session_id": .string("runtime")])
        default: throw BotFailure.unsupported
        }
    }

    func sessionMessages(_ key: String, profile: String, offset: Int?) async throws -> [BotJSON]? {
        onRead?()
        await messagesGate?.wait()
        if let messagesFailure { throw messagesFailure }
        return offset == 0 ? rows : []
    }
}
