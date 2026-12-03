import XCTest
import Observation
import SwiftData
@testable import HermesMobile

/// A Hermes server's Sessions list (#1046): `SessionListViewModel` with a Hermes backend on a
/// scripted wire whose pages, read marks and live states are the shapes the 0.21.5 pin answers.
@MainActor final class HermesSessionListTests: XCTestCase {
    private let server = URL(string: "https://hermes.example")!
    private let connection = BotConnection(id: UUID(), name: "Mac", address: URL(string: "https://hermes.example")!,
                                           username: "user", password: "secret")
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "HermesSessionListTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Paging

    func testPagesLoadInTurnAndAShortPageEndsTheList() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page(rows(0..<100)), 100: page(rows(100..<130))]
        let list = makeList(wire)

        await list.openHermes()
        XCTAssertTrue(list.hasMoreSessions)
        await list.loadMoreHermesSessions()
        await list.loadMoreHermesSessions()

        XCTAssertEqual(wire.pageReads.map(\.offset), [0, 100])
        XCTAssertEqual(list.sessions.count, 130)
        XCTAssertFalse(list.hasMoreSessions)
    }

    /// Every page repeats the pinned rows it missed, archived ones included: each shows once,
    /// pinned first, and an archived one never.
    func testPinnedBackFillShowsOnceAndArchivedPinnedRowsNever() async {
        let wire = HermesSessionListWire()
        let pinned = HermesSessionRow(id: "pinned", lastActive: 1, pinned: true)
        let archived = HermesSessionRow(id: "archived", lastActive: 2, pinned: true, archived: true)
        wire.pages["default"] = [0: page(rows(0..<100) + [pinned, archived]),
                                 100: page([pinned, archived] + rows(100..<110))]
        let list = makeList(wire)

        await list.openHermes()
        await list.loadMoreHermesSessions()

        let shown = list.visibleSessions(searchText: "", selectedProjectID: nil).compactMap(\.sessionId)
        XCTAssertEqual(shown.count, 111)
        XCTAssertEqual(shown.first, "pinned")
        XCTAssertEqual(shown.filter { $0 == "pinned" }.count, 1)
        XCTAssertFalse(shown.contains("archived"))
    }

    /// A list read that begins while "Load more" waits replaces it and reads that page itself,
    /// so the list still pages past 100 rows and "Load more" never stays disabled.
    func testAListReadDuringLoadMoreReadsThatPageItself() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page(rows(0..<100)), 100: page(rows(100..<130))]
        let list = makeList(wire)
        await list.openHermes()

        wire.holdsPages = true
        let more = Task { await list.loadMoreHermesSessions() }
        await waitUntil("next page parked") { wire.pageReads.count == 2 }
        wire.emit("sessions.changed")
        await waitUntil("list read parked") { wire.pageReads.count == 3 }
        XCTAssertTrue(list.isLoadingMoreSessions, "the next page is still on its way")
        wire.holdsPages = false
        wire.release()
        await more.value
        await waitUntil("both pages applied") { !list.isLoadingMoreSessions }

        XCTAssertEqual(wire.pageReads.map(\.offset), [0, 100, 0, 100])
        XCTAssertEqual(list.sessions.count, 130)
        XCTAssertFalse(list.hasMoreSessions)
    }

    // MARK: Rows

    /// The attachment-title rule (#1046 comment of 2026-10-05): a title or `preview` drops the
    /// reference lines a Hermex send appends, whole or cut off by the host, and falls back to
    /// the first attachment's name, or to nothing.
    func testTitlesAndPreviewsDropAttachmentReferences() {
        let image = "[The user attached an image: dashboard_20261005_120000_0123abcd_IMG_2041.jpg]"
        let examine = "[Examine it with the vision_analyze tool using image_url: /h/.hermes/images/dashboard_20261005_120000_0123abcd_IMG_2041.jpg]"
        let rows: [(text: String, shown: String?)] = [
            (image + "\n" + examine, "IMG_2041.jpg"),
            (image + " " + examine, "IMG_2041.jpg"),
            ("[The user attached an image: dashboard_20261005_120000_0123a...", nil),
            ("[The user attached an image…", nil),
            ("What breed is this?\n\n" + image + "\n" + examine, "What breed is this?"),
            ("What breed is this?  [The user attached an image: dashboard_202...", "What breed is this?"),
            ("@file:`/Users/someone/.hermes/attachments/1b9d6bcd-bbfd-4b2d-9b5d-ab8dfbbd4bed-report.pdf`", "report.pdf"),
            ("Summarize report.pdf @file:`/Users/someone/.hermes/attach...", "Summarize report.pdf"),
            ("Plan the launch for the new pricing page and draft the e...", "Plan the launch for the new pricing page and draft the e..."),
            ("Email bob@example.com about [the plan]", "Email bob@example.com about [the plan]")
        ]
        for row in rows {
            XCTAssertEqual(MessageAttachment.hermesTitle(row.text), row.shown, row.text)
        }

        let untitled = HermesSessionRow(id: "a", preview: "What breed is this?  [The user attached an image: dashb...")
        XCTAssertEqual(SessionRowView.displayTitle(for: untitled.summary(in: "default")), "What breed is this?")
        let photoOnly = HermesSessionRow(id: "b", title: "[The user attached an image…",
                                         preview: "[The user attached an image: dashboard_20261005_120000_0123a...")
        XCTAssertEqual(SessionRowView.displayTitle(for: photoOnly.summary(in: "default")), "Untitled Session")
    }

    // MARK: Unread

    /// Opening a row clears its dot at once and marks it read on the host, so Desktop agrees.
    /// A write the host refuses shows the host's mark again.
    func testOpeningARowMarksItReadAndARefusedWriteShowsItUnreadAgain() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: true, profile: "default")])]
        let list = makeList(wire)
        await list.openHermes()
        let row = try XCTUnwrap(list.sessions.first)
        XCTAssertTrue(list.isUnread(row))

        wire.holdsUnread = true
        wire.unreadFails = true
        list.beginViewing(row)
        XCTAssertFalse(list.isUnread(row), "the dot clears before the host answers")
        await waitUntil("write sent") { wire.unreadWrites.count == 1 }
        XCTAssertEqual(wire.unreadWrites.first, .init(key: "a", profile: "default", unread: false))
        wire.release()
        await waitUntil("rolled back") { list.isUnread(row) }
    }

    /// Marking a row unread and opening it at once makes two marks. Sent together they could
    /// land in either order and leave the older one on the host, so the newer waits for the
    /// older to land.
    func testASessionsMarksReachTheHostInTheOrderTheyWereMade() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: false)])]
        let list = makeList(wire)
        await list.openHermes()
        let row = try XCTUnwrap(list.sessions.first)

        wire.holdsUnread = true
        list.toggleUnread(row)
        await waitUntil("unread mark sent") { wire.unreadWrites.count == 1 }
        list.beginViewing(row)
        // One main-queue turn: a write started alongside the first would be on the wire now.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(wire.unreadWrites.count, 1, "the read mark waits while the unread mark is out")
        XCTAssertFalse(list.isUnread(row), "the newer mark shows at once")

        wire.holdsUnread = false
        wire.release()
        await waitUntil("read mark sent") { wire.unreadWrites.count == 2 }
        XCTAssertEqual(wire.unreadWrites.map(\.unread), [true, false])
        XCTAssertFalse(list.isUnread(row))
    }

    /// The reply you just watched finished after the chat marked the session read, so the
    /// host calls it unread: the return marks it read at once, and the first read after
    /// returning marks it read again, and only it.
    func testReturningFromAChatMarksItReadAgain() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: false), HermesSessionRow(id: "b", unread: true)])]
        let list = makeList(wire)
        await list.openHermes()
        list.beginViewing(try XCTUnwrap(list.sessions.first { $0.sessionId == "a" }))
        list.pauseHermes()
        await waitUntil("open write") { wire.unreadWrites.count == 1 }

        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: true), HermesSessionRow(id: "b", unread: true)])]
        list.noteHermesReturn(from: "a")
        await list.openHermes()
        await waitUntil("marked read again") { wire.unreadWrites.count == 3 }

        XCTAssertEqual(wire.unreadWrites.map(\.key), ["a", "a", "a"])
        XCTAssertEqual(wire.unreadWrites.map(\.unread), [false, false, false])
        XCTAssertEqual(list.sessions.map { list.isUnread($0) }, [false, true])
    }

    /// The list rests while a chat covers it (build 96's stale list): a `sessions.changed`
    /// that lands covered reads nothing, and the open that resumes listening reads the
    /// changed rows at once — live again with no manual refresh.
    func testAChangedListReadsAgainOnceTheChatThatCoveredItCloses() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: false)])]
        let list = makeList(wire)
        await list.openHermes()
        XCTAssertEqual(list.sessions.count, 1)

        // The chat covers the list: events are ignored, however many arrive.
        list.pauseHermes()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a"), HermesSessionRow(id: "b")])]
        for _ in 0..<3 { wire.emit("sessions.changed") }
        await list.noteHermesReturn(from: "a")
        await waitUntil("no read while covered") { wire.pageReads.count == 1 && list.sessions.count == 1 }

        // The chat closed: the list listens again and reads at once.
        await list.openHermes()
        await waitUntil("fresh rows") { list.sessions.count == 2 }
        XCTAssertEqual(wire.pageReads.map(\.offset), [0, 0])
    }

    /// A list read that began before the chat closed carries pages from before the reply, so
    /// it must never settle: the return discards it — marking the seen chat read at once —
    /// and the read that follows marks it read again rather than showing the host's stale
    /// unread mark.
    func testAReadBegunBeforeTheChatClosedIsDiscardedNotApplied() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: false)])]
        let list = makeList(wire)
        await list.openHermes()

        // A read is out when the chat closes; the host has since marked the seen chat unread.
        wire.holdsPages = true
        wire.emit("sessions.changed")
        await waitUntil("read parked") { wire.pageReads.count == 2 }
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: true)])]
        list.noteHermesReturn(from: "a")
        wire.holdsPages = false
        wire.release()

        await waitUntil("marked read again") { wire.unreadWrites.count == 2 }
        XCTAssertEqual(wire.unreadWrites.map(\.unread), [false, false], "the seen chat is marked read, not unread")
        await waitUntil("fresh read applied") {
            list.sessions.count == 1 && list.sessions.first.map { !list.isUnread($0) } == true
        }
    }

    /// Leaving a chat clears its row's dot at once — the chat was just watched — with the
    /// read mark that tells the host, before any read of the list runs.
    func testLeavingAChatClearsItsUnreadDotBeforeAnyRead() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: true)])]
        let list = makeList(wire)
        await list.openHermes()
        let row = try XCTUnwrap(list.sessions.first)

        // The chat opens on the unread row, and its read mark is refused: the dot comes back.
        wire.unreadFails = true
        list.beginViewing(row)
        await waitUntil("refused write") { wire.unreadWrites.count == 1 }
        XCTAssertTrue(list.isUnread(row), "the host's mark shows again after a refused write")
        wire.unreadFails = false

        // The chat covers the list, so the return reads nothing yet.
        list.pauseHermes()
        list.noteHermesReturn(from: "a")
        XCTAssertFalse(list.isUnread(row), "the dot clears the moment the chat closes")
        await waitUntil("read mark sent") { wire.unreadWrites.count == 2 }
        XCTAssertEqual(wire.unreadWrites.last, .init(key: "a", profile: "default", unread: false))

        // The reply finished while the chat was open, so the host calls it unread: the read
        // that follows marks it seen again.
        await list.openHermes()
        await waitUntil("marked read again") { wire.unreadWrites.count == 3 }
        XCTAssertEqual(list.sessions.map { list.isUnread($0) }, [false])
    }

    /// A reply that finishes after the chat closed — the user never watched it land — shows
    /// its dot: the mark a return wrote settles only marks the host had when a read began.
    func testAReplyThatFinishesAfterTheReturnShowsItsDot() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: false)])]
        let list = makeList(wire)
        await list.openHermes()
        let row = try XCTUnwrap(list.sessions.first)

        list.beginViewing(row)
        await waitUntil("open write") { wire.unreadWrites.count == 1 }
        list.pauseHermes()
        list.noteHermesReturn(from: "a")
        await list.openHermes()
        await waitUntil("return settled") { wire.unreadWrites.count >= 2 && !list.isUnread(row) }

        // A newer reply lands once the user is back on the list.
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", unread: true)])]
        wire.emit("sessions.changed")
        await waitUntil("the newer reply shows") {
            list.sessions.first { $0.sessionId == "a" }.map { list.isUnread($0) } == true
        }
    }

    // MARK: Live state

    /// `session.active_list` marks the listed rows by session key; idle and other Profiles'
    /// runtimes mark nothing.
    func testLiveStatesMarkListedRowsBySessionKey() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page(["a", "b", "c"].map { HermesSessionRow(id: $0) })]
        wire.active = [live("a", "streaming"), live("b", "waiting"), live("b", "working"), live("c", "idle"),
                       live("elsewhere", "working")]
        let list = makeList(wire)

        await list.openHermes()
        await waitUntil("states read") { !list.attentionStatesBySessionID.isEmpty }

        XCTAssertEqual(list.attentionStatesBySessionID, ["a": .working, "b": .input])
    }

    // MARK: Refresh

    /// A burst of `sessions.changed` reads once; events while that read is out ask for one more
    /// after it, and the list ends on the host's latest rows.
    func testSessionsChangedBurstsReadOnceAndQueueOneMore() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "First")])]
        let list = makeList(wire)
        await list.openHermes()

        wire.holdsPages = true
        for _ in 0..<3 { wire.emit("sessions.changed") }
        await waitUntil("burst read parked") { wire.pageReads.count == 2 }
        for _ in 0..<3 { wire.emit("sessions.changed") }
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "Latest")])]
        wire.holdsPages = false
        wire.release()
        await waitUntil("trailing read applied") { list.sessions.first?.title == "Latest" }

        XCTAssertEqual(wire.pageReads.count, 3, "open, the burst's read and exactly one more")
    }

    /// A read that began before a newer one never replaces the newer one's rows.
    func testOnlyTheNewestReadApplies() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "Old")])]
        let list = makeList(wire)
        await list.openHermes()

        wire.holdsPages = true
        wire.emit("sessions.changed")
        await waitUntil("stale read parked") { wire.pageReads.count == 2 }
        wire.holdsPages = false
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "New")])]
        await list.openHermes()
        XCTAssertEqual(list.sessions.first?.title, "New")

        wire.release()
        await waitUntil("stale read answered") { wire.answeredPages == 3 }
        XCTAssertEqual(list.sessions.first?.title, "New")
    }

    // MARK: Connection

    /// A lost socket reconnects quietly over the rows. A refusal the user has to act on, such
    /// as a host below the minimum release, stops there and is kept as the list's error.
    func testOnlyALostSocketReconnects() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a")])]
        let list = makeList(wire, reconnectDelays: [.zero])
        await list.openHermes()

        wire.onDisconnect?(BotFailure.transport)
        await waitUntil("reconnected") { wire.connects == 2 }
        XCTAssertNil(list.sessionLoadError)

        wire.onDisconnect?(BotFailure.outdated("0.20.0"))
        XCTAssertFalse(list.isHermesConnected)
        XCTAssertEqual(list.sessionLoadError as? BotFailure, .outdated("0.20.0"))
        XCTAssertEqual(list.sessions.map(\.sessionId), ["a"], "the rows stay")
    }

    /// A client that left the socket without a word answers every read `.stale`: the next read
    /// reconnects instead of leaving the list stale for as long as it is open.
    func testAClientThatLeftTheSocketReconnects() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "Old")])]
        let list = makeList(wire, reconnectDelays: [.zero])
        await list.openHermes()

        wire.pageFailure = .stale
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", title: "New")])]
        await list.openHermes()
        await waitUntil("reconnected and read") { list.sessions.first?.title == "New" }

        XCTAssertEqual(wire.connects, 2)
    }

    // MARK: Profiles

    func testSwitchingProfileListsItsSessionsAndSavesThePick() async {
        let wire = HermesSessionListWire()
        wire.pages = ["default": [0: page([HermesSessionRow(id: "d")])], "research": [0: page([HermesSessionRow(id: "r")])]]
        let list = makeList(wire)
        await list.openHermes()
        XCTAssertEqual(list.hermesProfiles, ["default", "research"])

        await list.selectHermesProfile("research")

        XCTAssertEqual(list.hermesProfile, "research")
        XCTAssertEqual(list.sessions.map(\.sessionId), ["r"])
        XCTAssertEqual(wire.calls.last { $0.method == "session.most_recent" }?.profile, "research",
                       "the host watches the new Profile's store")
        XCTAssertEqual(defaults.string(forKey: HermesProfilePreference.key(for: server)), "research",
                       "the composer's Profile chip shares the pick")
    }

    /// A Profile deleted on the host answers 4064: the list drops it as the server's pick and
    /// moves to the Profile the host's dashboard runs.
    func testARemovedProfileMovesToTheHostsCurrentProfile() async {
        let wire = HermesSessionListWire()
        wire.removed = ["gone"]
        wire.current = "research"
        wire.pages = ["research": [0: page([HermesSessionRow(id: "r")])]]
        HermesProfilePreference.save("gone", for: server, in: defaults)
        let list = makeList(wire, profile: "gone")

        await list.openHermes()

        XCTAssertEqual(list.hermesProfile, "research")
        XCTAssertEqual(list.sessions.map(\.sessionId), ["r"])
        XCTAssertNil(list.errorMessage)
        XCTAssertNil(defaults.string(forKey: HermesProfilePreference.key(for: server)))
    }

    // MARK: All Profiles (#709)

    /// All Profiles lists every Profile's sessions, each row in its own Profile, watches every
    /// Profile's store and is remembered for the server; New Session keeps the pick. Picking a
    /// Profile goes back to its sessions alone.
    func testAllProfilesListsEveryProfileUntilOneIsPicked() async {
        let wire = HermesSessionListWire()
        wire.pages = ["default": [0: page([HermesSessionRow(id: "d", lastActive: 1)])],
                      "research": [0: page([HermesSessionRow(id: "r", lastActive: 2)])]]
        let list = makeList(wire)
        await list.openHermes()

        await list.showAllHermesProfiles()

        XCTAssertEqual(list.visibleSessions(searchText: "", selectedProjectID: nil).map { "\($0.sessionId!)@\($0.profile!)" },
                       ["r@research", "d@default"])
        XCTAssertEqual(Set(wire.calls.filter { $0.method == "session.most_recent" }.compactMap(\.profile)), ["default", "research"])
        XCTAssertTrue(HermesProfilePreference.showsAllProfiles(for: server, in: defaults))
        XCTAssertEqual(list.hermesProfile, "default", "New Session still opens in the pick")

        await list.selectHermesProfile("research")

        XCTAssertFalse(list.hermesShowsAllProfiles)
        XCTAssertEqual(list.sessions.map(\.sessionId), ["r"])
        XCTAssertFalse(HermesProfilePreference.showsAllProfiles(for: server, in: defaults))
    }

    /// A merged list holds back rows older than the oldest row a Profile with more pages has read,
    /// pinned rows aside, so the next page never lands above rows already shown. "Load more" reads
    /// the next page of each Profile with more, and none of a Profile at its end.
    func testAllProfilesHoldsBackOlderRowsUntilTheNextPagesAreIn() async {
        let wire = HermesSessionListWire()
        wire.pages = ["default": [0: page(rows(0..<100)), 100: page(rows(100..<110))],
                      "research": [0: page([HermesSessionRow(id: "new", lastActive: 20_000),
                                            HermesSessionRow(id: "old", lastActive: 1),
                                            HermesSessionRow(id: "pinned", lastActive: 0, pinned: true)])]]
        HermesProfilePreference.saveShowsAllProfiles(true, for: server, in: defaults)
        let list = makeList(wire)

        await list.openHermes()

        var shown = Set(list.sessions.compactMap(\.sessionId))
        XCTAssertTrue(shown.isSuperset(of: ["new", "pinned"]))
        XCTAssertFalse(shown.contains("old"), "the default Profile's next page may hold newer rows")
        XCTAssertEqual(shown.count, 102)
        XCTAssertTrue(list.hasMoreSessions)

        await list.loadMoreHermesSessions()

        shown = Set(list.sessions.compactMap(\.sessionId))
        XCTAssertTrue(shown.contains("old"))
        XCTAssertEqual(shown.count, 113)
        XCTAssertFalse(list.hasMoreSessions)
        XCTAssertEqual(wire.pageReads.filter { $0.profile == "research" }.map(\.offset), [0])
    }

    /// A Profile added on another client joins All Profiles on the next refresh, which names it on
    /// the socket so its changes reach the list too.
    func testRefreshingAllProfilesListsAProfileAddedElsewhere() async {
        let wire = HermesSessionListWire()
        wire.pages = ["default": [0: page([HermesSessionRow(id: "d", lastActive: 1)])],
                      "research": [0: page([])], "ops": [0: page([HermesSessionRow(id: "o", lastActive: 3)])]]
        HermesProfilePreference.saveShowsAllProfiles(true, for: server, in: defaults)
        let list = makeList(wire)
        await list.openHermes()
        XCTAssertEqual(list.sessions.map(\.sessionId), ["d"])

        wire.profiles = ["default", "research", "ops"]
        await list.refreshHermes()

        XCTAssertEqual(Set(list.sessions.compactMap(\.sessionId)), ["d", "o"])
        XCTAssertEqual(wire.calls.last { $0.method == "session.most_recent" && $0.profile == "ops" }?.profile, "ops")
    }

    /// A pick removed on another client while All Profiles shows (here, opened offline on the saved
    /// pick) moves to the host's current Profile, so New Session never opens in a missing one.
    func testAllProfilesMovesOffAPickTheHostNoLongerHas() async {
        let wire = HermesSessionListWire()
        wire.current = "research"
        wire.pages = ["default": [0: page([])], "research": [0: page([])]]
        HermesProfilePreference.save("gone", for: server, in: defaults)
        HermesProfilePreference.saveShowsAllProfiles(true, for: server, in: defaults)
        let list = makeList(wire, profile: "gone")

        await list.openHermes()

        XCTAssertEqual(list.hermesProfile, "research")
        XCTAssertNil(defaults.string(forKey: HermesProfilePreference.key(for: server)))
        XCTAssertTrue(list.hermesShowsAllProfiles)
    }

    /// The home's list opens on no Profile (#709): it takes the one the host's dashboard runs.
    func testAListWithoutAProfileOpensOnTheHostsCurrentProfile() async {
        let wire = HermesSessionListWire()
        wire.current = "research"
        wire.pages = ["research": [0: page([HermesSessionRow(id: "r")])]]
        let list = makeList(wire, profile: nil)

        await list.openHermes()

        XCTAssertEqual(list.hermesProfile, "research")
        XCTAssertEqual(list.sessions.map(\.sessionId), ["r"])
    }

    /// A search of All Profiles asks the host once for each Profile.
    func testAllProfilesSearchesEveryProfile() async {
        let wire = HermesSessionListWire()
        wire.pages = ["default": [0: page([])], "research": [0: page([])]]
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "far", title: "Nimbus plan"))]
        HermesProfilePreference.saveShowsAllProfiles(true, for: server, in: defaults)
        let list = makeList(wire)
        await list.openHermes()

        await list.searchSessions(query: "nimbus", debounceNanoseconds: 0)

        XCTAssertEqual(wire.searches.map(\.profile).sorted(), ["default", "research"])
        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["far"])
    }

    // MARK: Shortcuts

    /// A list that read the host and then lost it, closed or dropped, still opens a Shortcut's
    /// new chat at once (#1180) — offline-first, locally, as a new chat that queues its first
    /// message — and it opens the same way once the list reads the host again.
    func testANewChatOpensLocallyAfterTheListLosesTheHost() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a")])]
        let list = makeList(wire)
        let entry = HermesSessionListEntry(server: server, connection: connection, profile: "default")
        let request = HermesNewChatDestination(server: server, profile: "research")
        let chat = { request.chat(on: entry, listed: list.hermesProfile, isLive: list.isHermesLive) }
        await list.openHermes()
        XCTAssertTrue(list.isHermesLive)

        list.closeHermes()
        XCTAssertFalse(list.isHermesLive)
        XCTAssertEqual(chat()?.target, .new(profile: "research"),
                       "Opens locally once the list closes its connection")
        await list.openHermes()
        XCTAssertEqual(chat()?.target, .new(profile: "research"))

        wire.onDisconnect?(BotFailure.transport)
        XCTAssertFalse(list.isHermesLive)
        XCTAssertEqual(chat()?.target, .new(profile: "research"),
                       "Opens locally once the list's socket drops")
        await list.openHermes()
        XCTAssertEqual(chat()?.target, .new(profile: "research"))
    }

    /// A Shortcut's new chat arriving while a cached chat covers the paused list (#1180) closes
    /// it at once and opens offline — a local new chat that queues its first message — and the
    /// list still reads the host again (its appearing reopens it), with the same chat after it.
    func testAHeldNewChatOverACachedChatOpensAtOnceOffline() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a")])]
        wire.connectFailure = BotFailure.transport
        let list = makeList(wire)
        await list.openHermes()
        let entry = HermesSessionListEntry(server: server, connection: connection, profile: "default")
        var covers = HermesSessionListCovers()
        covers.chat = HermesSessionChat(server: server, connection: connection, target: .session(profile: "default", key: "a"))
        list.pauseHermes()
        let request = HermesNewChatDestination(server: server, profile: "research")

        XCTAssertTrue(covers.open(request, on: entry, listed: list.hermesProfile, isLive: list.isHermesLive),
                      "The new chat opens locally, with no live read")
        XCTAssertEqual(covers.chat?.target, .new(profile: "research"))

        wire.connectFailure = nil
        await list.openHermes()
        XCTAssertTrue(covers.open(request, on: entry, listed: list.hermesProfile, isLive: list.isHermesLive))
        XCTAssertEqual(covers.chat?.target, .new(profile: "research"))
    }

    /// A share arriving while a new-session chat covers a list the trip to the sharing app closed
    /// (#1212) closes that chat at once and opens offline as a new session — a local chat that
    /// queues its share — rather than waiting for the user to go back to Sessions.
    func testAShareOverAChatTheBackgroundClosedOpensAtOnceOffline() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a")])]
        let list = makeList(wire)
        await list.openHermes()
        let entry = HermesSessionListEntry(server: server, connection: connection, profile: "default")
        var covers = HermesSessionListCovers()
        covers.chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.pauseHermes()
        list.closeHermes()
        let share = SharedImportReservation(itemID: "item", reservationID: "reservation", createdAt: Date(),
                                            sharedImport: SharedImport(draft: "Read this", attachments: []))

        guard case .chat(let chat)? = covers.open(share, on: entry, listed: list.hermesProfile,
                                                  isLive: list.isHermesLive) else {
            return XCTFail("The share opens a new session at once, offline")
        }
        XCTAssertEqual(chat.target, .new(profile: "default"))
        XCTAssertNil(covers.chat, "The covering chat closed when the share opened")

        await list.openHermes()
        guard case .chat(let afterRead)? = covers.open(share, on: entry, listed: list.hermesProfile,
                                                       isLive: list.isHermesLive) else {
            return XCTFail("The share opens a new session once the list reads the host")
        }
        XCTAssertEqual(afterRead.target, .new(profile: "default"))
    }

    // MARK: New chats

    /// New Session shows its row the moment it opens: the host holds none until the chat's
    /// first prompt, so the placeholder stands in at the top of the list, and a read with
    /// no row for it yet keeps it.
    func testANewChatShowsItsPlaceholderRowAtOnce() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        await list.openHermes()

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)

        XCTAssertEqual(list.sessions.count, 2, "the row shows without any read")
        let row = try XCTUnwrap(list.sessions.first { $0.sessionId != "a" })
        XCTAssertEqual(row.profile, "default")
        XCTAssertEqual(list.visibleSessions(searchText: "", selectedProjectID: nil).first?.sessionId,
                       row.sessionId, "the new chat sorts to the top")

        // A read with nothing for the chat yet — the host lists no row before its first
        // prompt — keeps the placeholder.
        wire.emit("sessions.changed")
        await waitUntil("read kept the placeholder") {
            wire.pageReads.count == 2 && list.sessions.count == 2
        }
    }

    /// The key the new chat's create answers becomes its placeholder row's identity, so the
    /// row the host gains with its first prompt replaces the placeholder, never doubling it.
    func testTheRowAKeyNamesReplacesThePlaceholder() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        await list.openHermes()

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        let placeholder = try XCTUnwrap(list.sessions.first { $0.sessionId != "a" }?.sessionId)

        list.noteHermesNewChat(id: chat.id, key: "fresh")
        XCTAssertNil(list.sessions.first { $0.sessionId == placeholder }, "the row re-keys in place")
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).filter { $0 == "fresh" }.count, 1)

        // The user-action read the key asked for brings no row yet, so the keyed
        // placeholder stays; the row the first prompt gains then replaces it.
        await waitUntil("keyed read") { wire.pageReads.count == 2 }
        XCTAssertEqual(list.sessions.count, 2, "the keyed placeholder waits for its row")

        wire.pages["default"] = [0: page([HermesSessionRow(id: "fresh", lastActive: 200),
                                          HermesSessionRow(id: "a", lastActive: 100)])]
        wire.emit("sessions.changed")
        await waitUntil("the row replaced the placeholder") {
            list.sessions.contains { $0.sessionId == "fresh" && $0.lastMessageAt == 200 }
        }
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).filter { $0 == "fresh" }.count, 1,
                       "never two rows for one session")
    }

    /// A placeholder nothing confirms leaves once its grace ends, so no row ghosts — and,
    /// its create never having answered, the uncovered list is owed the notice.
    func testAnUnconfirmedPlaceholderLeavesOnceItsGraceEnds() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire, newChatGrace: .milliseconds(30))
        await list.openHermes()

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        XCTAssertEqual(list.sessions.count, 2)

        await waitUntil("the placeholder left") { list.sessions.count == 1 }
        XCTAssertEqual(list.sessions.compactMap(\.sessionId), ["a"])
        XCTAssertTrue(list.takeHermesNewChatNotice(), "the chat never started, so the list is owed its notice")
    }

    /// A create that fails takes its placeholder back — with the chat's retries gone once
    /// it closed, the row it promised never comes — while one that keyed keeps its row: its
    /// session is on the host.
    func testAFailedCreateTakesThePlaceholderBack() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        await list.openHermes()

        let failed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: failed)
        let keyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: keyed)
        list.noteHermesNewChat(id: keyed.id, key: "fresh")

        XCTAssertTrue(list.noteHermesNewChatFailed(id: failed.id))
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).sorted(), ["a", "fresh"])

        XCTAssertFalse(list.noteHermesNewChatFailed(id: keyed.id), "a keyed chat's session is real")
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).sorted(), ["a", "fresh"])
    }

    /// A lost socket takes the placeholders whose creates never answered back — the read the
    /// reconnect brings can hold no row for them — while a keyed one keeps its row.
    func testALostSocketTakesUnkeyedPlaceholdersBack() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire, reconnectDelays: [.seconds(3600)])
        await list.openHermes()

        let unkeyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: unkeyed)
        let keyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: keyed)
        list.noteHermesNewChat(id: keyed.id, key: "fresh")

        wire.onDisconnect?(BotFailure.transport)

        XCTAssertEqual(list.sessions.compactMap(\.sessionId).sorted(), ["a", "fresh"])
        XCTAssertTrue(list.takeHermesNewChatNotice(), "the swept chat never started, so the list is owed its notice")
    }

    /// A new chat closed before its create answered a key leaves no row on the host, so its
    /// placeholder leaves with it; one that keyed keeps its row for its first prompt to
    /// replace, and its close tells the host the session was read — the placeholder stands
    /// in for it until a read brings the row.
    func testAClosedUnkeyedNewChatLeavesItsPlaceholder() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        await list.openHermes()

        let unkeyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: unkeyed)
        let keyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: keyed)
        list.noteHermesNewChat(id: keyed.id, key: "fresh")

        list.noteHermesNewChatClosed(id: unkeyed.id)
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).sorted(), ["a", "fresh"])

        list.noteHermesNewChatClosed(id: keyed.id)
        XCTAssertEqual(list.sessions.compactMap(\.sessionId).sorted(), ["a", "fresh"])
        await waitUntil("read mark sent") { wire.unreadWrites.count == 1 }
        XCTAssertEqual(wire.unreadWrites, [.init(key: "fresh", profile: "default", unread: false)])
    }

    /// A keyed new chat closes after the reply its user watched: the row the first prompt
    /// gained had already replaced the placeholder while the chat was open, and the close
    /// counts as a return from the session the key names — its dot clears at once, the read
    /// mark reaches the host, and the read that uncovers the list settles it read again.
    func testAKeyedNewChatClosingMarksItsRowRead() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        await list.openHermes()

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        // The chat covers the list for its whole life, as one pushed over the rows does.
        list.pauseHermes()

        // The create answers with the host already holding the first prompt's row: the read
        // the answer asks for runs covered and replaces the placeholder with that row.
        wire.pages["default"] = [0: page([HermesSessionRow(id: "fresh", lastActive: 200, unread: true),
                                          HermesSessionRow(id: "a", lastActive: 100)])]
        list.noteHermesNewChat(id: chat.id, key: "fresh")
        await waitUntil("the row replaced the placeholder") {
            list.sessions.contains { $0.sessionId == "fresh" && $0.lastMessageAt == 200 }
        }
        let watched = try XCTUnwrap(list.sessions.first { $0.sessionId == "fresh" })
        XCTAssertTrue(list.isUnread(watched), "the reply finished while the chat was open")

        // The chat closes: the dot clears before any read, and the host is told.
        list.noteHermesNewChatClosed(id: chat.id)
        XCTAssertFalse(list.isUnread(watched), "the dot clears the moment the chat closes")
        await waitUntil("read mark sent") { wire.unreadWrites.count == 1 }
        XCTAssertEqual(wire.unreadWrites, [.init(key: "fresh", profile: "default", unread: false)])

        // The list uncovers: its read marks the row read again — the host still had it
        // unread — and the dot stays clear.
        await list.openHermes()
        await waitUntil("marked read again") { wire.unreadWrites.count == 2 }
        XCTAssertEqual(wire.unreadWrites.map(\.unread), [false, false])
        let settled = try XCTUnwrap(list.sessions.first { $0.sessionId == "fresh" })
        XCTAssertFalse(list.isUnread(settled))
    }

    /// A create that failed, timed out, or lost its socket owes the uncovered list its
    /// notice; a keyed chat and a late-answered create owe nothing. The keyed chat's session
    /// is on the host — its row is only late — and a create that answers after its row left
    /// keeps the promise the placeholder made.
    func testAKeyedOrLateAnsweredPlaceholderOwesNoNotice() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire, newChatGrace: .milliseconds(30))
        await list.openHermes()

        // Keyed: the session is real, so a row that never came within the grace owes nothing.
        let keyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: keyed)
        list.noteHermesNewChat(id: keyed.id, key: "fresh")
        await waitUntil("the keyed placeholder left") { list.sessions.count == 1 }
        XCTAssertFalse(list.takeHermesNewChatNotice(), "its row is only late, not lost")

        // A create answering after its row left clears the notice the rollback owed.
        let late = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: late)
        await waitUntil("the late placeholder left") { list.sessions.count == 1 }
        list.noteHermesNewChat(id: late.id, key: "fresh")
        XCTAssertFalse(list.takeHermesNewChatNotice(), "the late answer keeps the promise")
    }

    /// One new chat's answer keeps its own promise, not another's: the notice a rolled-back
    /// placeholder owes survives another chat's create answering — a chat the user moved into
    /// without the list uncovering — and only the owing chat's own late answer clears it.
    func testAnotherChatsAnswerDoesNotClearARolledBackChatsNotice() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire, newChatGrace: .milliseconds(30))
        await list.openHermes()

        let rolledBack = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: rolledBack)
        await waitUntil("the rolled-back placeholder left") { list.sessions.count == 1 }

        let working = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: working)
        list.noteHermesNewChat(id: working.id, key: "fresh")
        XCTAssertTrue(list.takeHermesNewChatNotice(), "the rolled-back chat still owes its notice")

        list.noteHermesNewChat(id: rolledBack.id, key: "fresh")
        XCTAssertFalse(list.takeHermesNewChatNotice(), "its own late answer keeps the promise")
    }

    /// A create's answer reads the list on the user-action path, not a background change's
    /// quiet time: with the change's debounce parked, the read still runs.
    func testACreateAnswerReadsTheListOnTheUserActionPath() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire, changeDebounce: .seconds(3600))
        await list.openHermes()

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        list.noteHermesNewChat(id: chat.id, key: "fresh")

        await waitUntil("the user-action read ran") { wire.pageReads.count == 2 }
    }

    /// The list reads on two clocks, and the split is the feature: a user's own action —
    /// leaving a chat, a create answering — waits 0.4 s for its read, while a background
    /// `sessions.changed` keeps its 1 s quiet time, so the rows the user changed settle
    /// sooner than the host's noise. Both clocks are pinned as the app builds them, so a
    /// change to either is a deliberate one.
    func testAUsersOwnActionWaitsLessThanAChange() {
        let source = HermesSessionListSource(connection: connection, profile: "default",
                                             makeWire: { _ in HermesSessionListWire() })
        XCTAssertEqual(source.userActionDebounce, .milliseconds(400))
        XCTAssertEqual(source.changeDebounce, .seconds(1))
    }

    /// The placeholder's cached copy shows a relaunch mid-flight, moves with the key the
    /// create answers, and leaves with the placeholder, surviving the end-reaching read that
    /// would sweep a row the pages lack.
    func testAPlaceholderIsCachedAndMovesWithItsKey() async throws {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: page([HermesSessionRow(id: "a", lastActive: 100)])]
        let list = makeList(wire)
        let context = try makeContext()
        await list.openHermes(modelContext: context)

        let chat = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: chat)
        let placeholder = try XCTUnwrap(list.sessions.first { $0.sessionId != "a" }?.sessionId)
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: "default", in: context)
            .compactMap(\.sessionId).sorted(), [placeholder, "a"].sorted())

        list.noteHermesNewChat(id: chat.id, key: "fresh")
        // The read the key asks for reaches the list's end, so only the merge with the
        // placeholder keeps the cached row a sweep would take.
        await waitUntil("keyed read applied") { wire.pageReads.count == 2 }
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: "default", in: context)
            .compactMap(\.sessionId).sorted(), ["a", "fresh"])

        // A chat that closes before its create answers takes its cached copy with it; the
        // keyed one keeps its row, its session real on the host.
        let unkeyed = HermesSessionChat(server: server, connection: connection, target: .new(profile: "default"))
        list.insertHermesPlaceholder(for: unkeyed)
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: "default", in: context)
            .compactMap(\.sessionId).count, 3)
        list.noteHermesNewChatClosed(id: unkeyed.id)
        XCTAssertEqual(try CacheStore.cachedHermesSessions(serverURL: server, profile: "default", in: context)
            .compactMap(\.sessionId).sorted(), ["a", "fresh"])
    }

    // MARK: Fixture

    private func makeList(_ wire: HermesSessionListWire, profile: String? = "default",
                          reconnectDelays: [Duration] = [.seconds(3600)], changeDebounce: Duration = .zero,
                          newChatGrace: Duration = .seconds(3600),
                          userActionDebounce: Duration = .zero) -> SessionListViewModel {
        SessionListViewModel(server: server, unreadStore: SessionUnreadStore(defaults: defaults), hermes: HermesSessionListSource(
            connection: connection, profile: profile, makeWire: { _ in wire }, preferences: defaults,
            changeDebounce: changeDebounce, userActionDebounce: userActionDebounce, newChatGrace: newChatGrace,
            statusPollInterval: .seconds(3600), reconnectDelays: reconnectDelays
        ))
    }

    private func makeContext() throws -> ModelContext {
        ModelContext(try ModelContainer(for: CachedSession.self, CachedMessage.self,
                                         configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    private func page(_ rows: [HermesSessionRow]) -> HermesSessionPage { HermesSessionPage(rows: rows) }

    /// Rows `s<n>`, newest first.
    private func rows(_ range: Range<Int>) -> [HermesSessionRow] {
        range.map { HermesSessionRow(id: "s\($0)", lastActive: Double(10_000 - $0)) }
    }

    /// One `session.active_list` item in the host's shape (`server.py` `_session_live_item`).
    private func live(_ key: String, _ status: String) -> BotJSON {
        .object(["id": .string("runtime-" + key), "session_key": .string(key), "status": .string(status),
                 "last_active": .number(100), "started_at": .number(90), "message_count": .number(2),
                 "model": .string("m"), "preview": .string(""), "title": .string(""), "current": .bool(false)])
    }

    /// Waits on observation of the list and the wire, never a clock, and fails once nothing
    /// changes for 5 s.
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

/// A Hermes server's Sessions list search (#1053): the host's matches merged into the loaded
/// rows, their snippets, labels and Bot Chat routing, on the scripted wire below.
@MainActor final class HermesSessionSearchTests: XCTestCase {
    private let server = URL(string: "https://hermes.example")!
    private let connection = BotConnection(id: UUID(), name: "Mac", address: URL(string: "https://hermes.example")!,
                                           username: "user", password: "secret")
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "HermesSessionSearchTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// Every parameter is sent: the Profile, a limit, and the sources the list leaves out, so a
    /// search never finds a row the list never shows. A typed `+` stays a `+`.
    func testTheSearchAsksForTheQueryInTheListedProfile() throws {
        let request = try HermesREST.sessionSearch(query: "c++ nimb", profile: "research")
            .request(base: URL(string: "https://hermes.example/base")!)

        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/base/api/sessions/search")
        XCTAssertEqual(request.url?.query, "q=c%2B%2B%20nimb&profile=research&limit=50&exclude_sources=cron,kanban,oneshot,subagent,tool")
        XCTAssertThrowsError(try HermesREST.sessionSearch(query: "", profile: "research").request(base: server))
        XCTAssertThrowsError(try HermesREST.sessionSearch(query: "nimb", profile: "").request(base: server))
    }

    /// The pin's shapes, as `scripts/local-hermes` answered them: a content match carries the
    /// message's marked snippet, an id match only the preview, and a match without the
    /// session's row has no `last_active`, so recency falls back to `session_started`. A result
    /// without an id is skipped.
    func testResultsReadAsRowsWithTheirSnippetsAndRecency() throws {
        let reply = Data(#"""
        {"results": [
          {"snippet": "Plan the >>>Nimbus<<< cloud migration", "role": "user", "source": "cli", "model": "hermex-stub",
           "session_started": 1791400926.3, "last_active": 1791400927.2, "session_id": "tip", "lineage_root": "root",
           "profile": "default", "id": "tip", "title": null, "started_at": 1791400926.3, "message_count": 4,
           "preview": "Plan the Nimbus cloud migration", "parent_session_id": null, "archived": false},
          {"snippet": "Draft release notes", "role": null, "session_started": 1791400930.9, "last_active": 1791400931.6,
           "session_id": "20261007_152208_588bfb", "lineage_root": "20261007_152208_588bfb", "profile": "default",
           "title": "Release notes", "archived": true},
          {"snippet": "the >>>nimbus<<< cluster", "role": "assistant", "session_started": 1791400900, "last_active": null,
           "session_id": "orphan", "lineage_root": "orphan", "profile": "default"},
          {"snippet": "no id", "role": "user"}
        ]}
        """#.utf8)

        let results = try JSONDecoder().decode(HermesSessionSearch.self, from: reply).results

        XCTAssertEqual(results.map(\.row.id), ["tip", "20261007_152208_588bfb", "orphan"])
        XCTAssertEqual(results.map(\.row.identity), ["root", "20261007_152208_588bfb", "orphan"])
        XCTAssertEqual(results.map(\.snippet), ["Plan the >>>Nimbus<<< cloud migration", nil, "the >>>nimbus<<< cluster"])
        XCTAssertEqual(results.map(\.row.lastActive), [1_791_400_927.2, 1_791_400_931.6, 1_791_400_900])
        XCTAssertEqual(results.map(\.row.archived), [false, true, nil])
        XCTAssertEqual(results[0].row.preview, "Plan the Nimbus cloud migration")
        XCTAssertEqual(results[0].row.messageCount, 4)
    }

    /// The loaded rows filter at once; the host's matches follow in its order, each merged by
    /// identity (a compression lineage's root): a loaded row shows as listed, pin and read mark
    /// included, with the host's snippet, and one the pages lack shows from the result. A row
    /// both found is listed once.
    func testHostMatchesMergeByLineageRootWithTheLoadedRows() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [
            HermesSessionRow(id: "plan", title: "Nimbus plan", lastActive: 30),
            HermesSessionRow(id: "tip", title: "Deploy notes", lastActive: 20, pinned: true, unread: true, lineageRootID: "root"),
            HermesSessionRow(id: "lunch", title: "Lunch", lastActive: 10)
        ])]
        wire.searchResults = [
            HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old chat", lastActive: 1, profile: "default",
                                                            lineageRootID: "old"), snippet: "the >>>nimbus<<< cluster"),
            HermesSessionSearchResult(row: HermesSessionRow(id: "tip", title: "Deploy notes", profile: "default", lineageRootID: "root"),
                                      snippet: ">>>Nimbus<<< rollout"),
            HermesSessionSearchResult(row: HermesSessionRow(id: "plan", title: "Nimbus plan", profile: "default", lineageRootID: "plan"))
        ]
        let list = makeList(wire)
        await list.openHermes()

        XCTAssertEqual(list.visibleSessions(searchText: "nimbus", selectedProjectID: nil).compactMap(\.sessionId), ["plan"],
                       "the loaded rows filter before the host answers")
        await list.searchSessions(query: " Nimbus ", debounceNanoseconds: 0)

        let shown = list.visibleSessions(searchText: "Nimbus", selectedProjectID: nil)
        XCTAssertEqual(shown.compactMap(\.sessionId), ["plan", "old", "tip"])
        XCTAssertEqual(wire.searches.map(\.query), ["nimbus"])
        XCTAssertEqual(wire.searches.map(\.profile), ["default"])
        let tip = shown[2]
        XCTAssertEqual(tip.pinned, true)
        XCTAssertTrue(list.isUnread(tip))
        XCTAssertEqual(list.searchExcerpt(for: tip, searchText: "Nimbus")?.text, "Nimbus rollout")
        XCTAssertEqual(list.searchExcerpt(for: shown[1], searchText: "Nimbus")?.text, "the nimbus cluster")
        XCTAssertNil(list.searchExcerpt(for: shown[0], searchText: "Nimbus"), "an id or title match has no excerpt")
        XCTAssertNil(list.searchExcerpt(for: tip, searchText: "rollout"), "another screen's query shows none")
    }

    /// An archived match is labeled "Archived" and opens as a session. A bot's Bot Chat is named
    /// after its Profile and opens in that bot, not as a session, without the session actions.
    func testArchivedAndBotChatMatchesAreLabeledAndRouted() async throws {
        let wire = HermesSessionListWire()
        wire.searchResults = [
            HermesSessionSearchResult(row: HermesSessionRow(id: "gone", title: "Old launch", archived: true, profile: "default")),
            HermesSessionSearchResult(row: HermesSessionRow(id: "bot", title: "Bot Chat", hidden: true, profile: "default"))
        ]
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "launch", debounceNanoseconds: 0)

        let shown = list.visibleSessions(searchText: "launch", selectedProjectID: nil)
        let archived = try XCTUnwrap(shown.first { $0.sessionId == "gone" })
        XCTAssertTrue(SessionRowView.accessibilityStateLabels(for: archived, isViewingCachedData: false, labelsArchived: true)
            .contains("Archived"))
        XCTAssertFalse(SessionRowView.accessibilityStateLabels(for: archived, isViewingCachedData: false).contains("Archived"),
                       "the Archived screen's rows go unlabeled")
        XCTAssertEqual(archived.hermesTarget(listedIn: "default"), .session(profile: "default", key: "gone"))
        XCTAssertNil(archived.hermesBot(on: server, connectionID: connection.id))
        XCTAssertTrue(SessionRowActionPolicy.offersMutationActions(for: archived))
        XCTAssertFalse(SessionRowActionPolicy.offersArchive(for: archived), "the Archived screen restores it")

        let bot = try XCTUnwrap(shown.first { $0.sessionId == "bot" })
        XCTAssertEqual(SessionRowView.displayTitle(for: bot), "Bot Chat · default")
        XCTAssertEqual(bot.hermesBot(on: server, connectionID: connection.id),
                       BotDestination(server: server, connectionID: connection.id, profile: "default"))
        XCTAssertFalse(SessionRowActionPolicy.offersMutationActions(for: bot), "pinning would unhide it")
        XCTAssertFalse(list.canToggleUnread(bot), "the Bots inbox keeps its own read mark")
        XCTAssertTrue(list.canToggleUnread(archived))
    }

    /// A Profile's room sessions (`Group: <room id>`, and Desktop's `Group: <name> · …`) are never
    /// a match (#1146): a regular chat opened on one fails to send or desyncs the room. The reply
    /// has no `hidden`, so the title is the tell.
    func testARoomSessionIsNeverASearchMatch() throws {
        let reply = """
        {"results": [
          {"session_id": "room", "title": "Group: room-1", "snippet": ">>>nimbus<<<", "role": "user"},
          {"session_id": "desktop-room", "title": "Group: Launch · Ops", "snippet": ">>>nimbus<<<", "role": "assistant"},
          {"session_id": "bot", "title": "Bot Chat", "snippet": ">>>nimbus<<<", "role": "assistant"},
          {"session_id": "plan", "title": "Plan", "snippet": ">>>nimbus<<<", "role": "user"}
        ]}
        """
        let search = try JSONDecoder().decode(HermesSessionSearch.self, from: Data(reply.utf8))
        XCTAssertEqual(search.results.map(\.row.id), ["bot", "plan"])
    }

    /// No list read refreshes the host's matches, so a delete, archive or rename confirmed here
    /// shows on them: the deleted match leaves, the archived one is labeled, the renamed one
    /// shows its new title, and the host is not searched again.
    func testAMatchChangedHereShowsTheChange() async throws {
        let wire = HermesSessionListWire()
        wire.searchResults = ["gone", "old", "draft"].map { id in
            HermesSessionSearchResult(row: HermesSessionRow(id: id, title: "Plan \(id)", profile: "default"), snippet: ">>>nimbus<<<")
        }
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "nimbus", debounceNanoseconds: 0)
        let shown = list.visibleSessions(searchText: "nimbus", selectedProjectID: nil)
        XCTAssertEqual(shown.compactMap(\.sessionId), ["gone", "old", "draft"])

        let deleted = await list.delete(shown[0])
        let archived = await list.archive(shown[1])
        let renamed = await list.rename(shown[2], to: "Nimbus draft")

        XCTAssertEqual([deleted, archived, renamed], [true, true, true])
        XCTAssertEqual(wire.changes, [.archived(true), .title("Nimbus draft")])
        let after = list.visibleSessions(searchText: "nimbus", selectedProjectID: nil)
        XCTAssertEqual(after.compactMap(\.sessionId), ["old", "draft"])
        XCTAssertEqual(after.map(\.archived), [true, nil])
        XCTAssertEqual(after.map(\.title), ["Plan old", "Nimbus draft"])
        XCTAssertEqual(wire.searches.count, 1)
    }

    /// A search that found the list's socket not yet attached, as a list opened searching
    /// starts one, runs once the socket is, and says nothing went wrong meanwhile.
    func testASearchBeforeTheSocketIsAttachedRunsOnceItIs() async {
        let wire = HermesSessionListWire()
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old", profile: "default"))]
        wire.holdsConnect = true
        let list = makeList(wire)
        let open = Task { await list.openHermes() }
        await waitUntil("connecting") { wire.connects == 1 }

        await list.searchSessions(query: "old", debounceNanoseconds: 0)
        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil), [])
        XCTAssertNil(list.searchErrorMessage)

        wire.release()
        await open.value

        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil).compactMap(\.sessionId), ["old"])
        XCTAssertEqual(wire.searches.map(\.query), ["old"])
    }

    /// The host's matches follow the project lanes as the list reads them again, so a match the
    /// loaded pages lack shows in the lane that now claims it.
    func testMatchesFollowTheProjectLanesReadAfterTheSearch() async {
        let wire = HermesSessionListWire()
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old", profile: "default"))]
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "old", debounceNanoseconds: 0)
        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: "p_1"), [])

        wire.projectTree = .object(["projects": .array([.object([
            "id": .string("p_1"), "label": .string("Launch"), "path": .string("/Users/me/launch"), "isAuto": .bool(false),
            "isNoProject": .bool(false), "sessionCount": .number(1), "sessionIds": .array([.string("old")])
        ])])])
        await list.openHermes()

        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: "p_1").compactMap(\.sessionId), ["old"])
    }

    /// Clearing the search shows the loaded list again, without the host's matches or snippets.
    func testClearingTheSearchRestoresTheList() async {
        let wire = HermesSessionListWire()
        wire.pages["default"] = [0: HermesSessionPage(rows: [HermesSessionRow(id: "a", title: "Alpha", lastActive: 2),
                                                             HermesSessionRow(id: "b", title: "Beta", lastActive: 1)])]
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old", profile: "default"),
                                                        snippet: ">>>alpha<<<")]
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "alpha", debounceNanoseconds: 0)
        XCTAssertEqual(list.visibleSessions(searchText: "alpha", selectedProjectID: nil).compactMap(\.sessionId), ["a", "old"])

        await list.searchSessions(query: "", debounceNanoseconds: 0)

        XCTAssertEqual(list.visibleSessions(searchText: "", selectedProjectID: nil).compactMap(\.sessionId), ["a", "b"])
        XCTAssertEqual(wire.searches.count, 1, "an empty query never asks the host")
    }

    /// The same search running again, as when a chat opened from its matches closes, keeps them
    /// on screen until the host answers; a new query clears them at once.
    func testRepeatingTheSearchKeepsItsMatchesUntilTheHostAnswers() async {
        let wire = HermesSessionListWire()
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old", profile: "default"))]
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "old", debounceNanoseconds: 0)

        wire.holdsSearch = true
        let again = Task { await list.searchSessions(query: "old", debounceNanoseconds: 0) }
        await waitUntil("search parked") { wire.searches.count == 2 }
        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil).compactMap(\.sessionId), ["old"])
        wire.release()
        await again.value

        let other = Task { await list.searchSessions(query: "older", debounceNanoseconds: 0) }
        await waitUntil("search parked") { wire.searches.count == 3 }
        XCTAssertEqual(list.visibleSessions(searchText: "older", selectedProjectID: nil), [])
        wire.release()
        await other.value
    }

    /// A delete confirmed while the same search runs again may postdate the host's answer, so
    /// that answer is dropped and the host asked again: the deleted match stays gone.
    func testAWriteConfirmedDuringARepeatedSearchIsNotUndoneByItsAnswer() async throws {
        let wire = HermesSessionListWire()
        wire.searchResults = ["gone", "kept"].map { HermesSessionSearchResult(row: HermesSessionRow(id: $0, title: "Old \($0)", profile: "default")) }
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "old", debounceNanoseconds: 0)
        let gone = try XCTUnwrap(list.visibleSessions(searchText: "old", selectedProjectID: nil).first)

        wire.holdsSearch = true
        let again = Task { await list.searchSessions(query: "old", debounceNanoseconds: 0) }
        await waitUntil("search parked") { wire.searches.count == 2 }
        let deleted = await list.delete(gone)
        wire.searchResults.removeFirst()
        wire.holdsSearch = false
        wire.release()
        await again.value

        XCTAssertTrue(deleted)
        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil).compactMap(\.sessionId), ["kept"])
        XCTAssertEqual(wire.searches.count, 3)
    }

    /// A list that reconnects (the socket dropped, or the app came back) searches again, since a
    /// match past the loaded pages that another device deleted meanwhile changes only then.
    func testAReconnectSearchesAgainSoAMatchDeletedElsewhereGoes() async throws {
        let wire = HermesSessionListWire()
        wire.searchResults = ["gone", "kept"].map { HermesSessionSearchResult(row: HermesSessionRow(id: $0, title: "Old \($0)", profile: "default")) }
        let list = makeList(wire)
        await list.openHermes()
        await list.searchSessions(query: "old", debounceNanoseconds: 0)

        wire.searchResults.removeFirst()
        wire.onDisconnect?(BotFailure.transport)
        await list.openHermes()

        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil).compactMap(\.sessionId), ["kept"])
        XCTAssertEqual(wire.searches.count, 2)
    }

    /// A search the list moved off its Profile from never applies there.
    func testASearchAnotherProfileReplacedIsDropped() async {
        let wire = HermesSessionListWire()
        wire.searchResults = [HermesSessionSearchResult(row: HermesSessionRow(id: "old", title: "Old", profile: "default"))]
        let list = makeList(wire)
        await list.openHermes()

        wire.holdsSearch = true
        let search = Task { await list.searchSessions(query: "old", debounceNanoseconds: 0) }
        await waitUntil("search parked") { wire.searches.count == 1 }
        await list.selectHermesProfile("research")
        wire.release()
        await search.value

        XCTAssertEqual(list.hermesProfile, "research")
        XCTAssertEqual(list.visibleSessions(searchText: "old", selectedProjectID: nil), [])
    }

    private func makeList(_ wire: HermesSessionListWire) -> SessionListViewModel {
        SessionListViewModel(server: server, unreadStore: SessionUnreadStore(defaults: defaults), hermes: HermesSessionListSource(
            connection: connection, profile: "default", makeWire: { _ in wire }, preferences: defaults,
            changeDebounce: .zero, statusPollInterval: .seconds(3600), reconnectDelays: [.seconds(3600)]
        ))
    }

    /// Waits on observation of the wire, never a clock, and fails once nothing changes for 5 s.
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

/// A scripted Hermes host for the Sessions list: pages by Profile and offset, read marks and
/// other changes, `session.active_list`, `profiles.list`, `session.most_recent`,
/// `session.delete`, `projects.tree` and the search (#1053). A test
/// can park page reads, read-mark writes or searches, and push gateway events.
@MainActor @Observable final class HermesSessionListWire: BotTransport {
    struct UnreadWrite: Equatable { let key: String; let profile: String; let unread: Bool }

    var replayEpoch: String? = "epoch"
    var onEvent: ((BotJSON) -> Void)?
    var onDisconnect: ((Error) -> Void)?
    var pages: [String: [Int: HermesSessionPage]] = [:]
    var active: [BotJSON] = []
    /// `delegation.status`'s `active` list: the subagents still running, each with its owner.
    var delegations: [BotJSON] = []
    /// While true, `session.active_list` waits for `release()`, answering what it held when asked.
    var holdsStatus = false
    var profiles = ["default", "research"]
    var current = "default"
    /// Profiles the host no longer has: 4064 over the socket, 404 over REST.
    var removed: Set<String> = []
    /// While true, page reads wait for `release()`, answering what they read when they arrived.
    var holdsPages = false
    var holdsUnread = false
    var unreadFails = false
    /// Thrown by the next page read instead of its page.
    var pageFailure: BotFailure?
    /// What every search answers, whatever its query. A search before `connect()` finishes is
    /// refused as `BotClient`'s is, with `.stale`.
    var searchResults: [HermesSessionSearchResult] = []
    var holdsSearch = false
    /// While true, `connect()` waits for `release()`.
    var holdsConnect = false
    /// Thrown by every `connect()` while set: a host that can't be reached, or a proxy answering for it (#1054).
    var connectFailure: Error?
    /// `projects.tree`'s reply; nil refuses the call.
    var projectTree: BotJSON?
    private(set) var attached = false
    private(set) var searches: [(query: String, profile: String)] = []
    private(set) var connects = 0
    private(set) var pageReads: [(profile: String, offset: Int)] = []
    private(set) var answeredPages = 0
    private(set) var unreadWrites: [UnreadWrite] = []
    /// Every other change written, each accepted with the title as sent.
    private(set) var changes: [HermesSessionChange] = []
    private(set) var calls: [(method: String, profile: String?)] = []
    @ObservationIgnored private var held: [CheckedContinuation<Void, Never>] = []

    func connect() async throws {
        connects += 1
        if holdsConnect { await withCheckedContinuation { held.append($0) } }
        if let connectFailure { throw connectFailure }
        attached = true
    }
    func close() {}

    func call(_ call: HermesCall, validateDispatch: (() throws -> Void)?) async throws -> BotJSON {
        let params = try call.params()
        calls.append((call.method, params["profile"]?.text))
        switch call.method {
        case "session.most_recent":
            if removed.contains(params["profile"]?.text ?? "") { throw BotFailure.rejected(4064) }
            return .object(["session_id": .null])
        case "session.active_list":
            let reply = BotJSON.object(["sessions": .array(active)])
            if holdsStatus { await withCheckedContinuation { held.append($0) } }
            return reply
        case "delegation.status": return .object(["active": .array(delegations)])
        case "profiles.list": return .object(["profiles": .array(profiles.map { .object(["name": .string($0)]) })])
        case "session.delete": return .object([:])
        case "projects.tree":
            guard let projectTree else { throw BotFailure.unsupported }
            return projectTree
        default: throw BotFailure.unsupported
        }
    }

    func currentProfile() async throws -> String { current }

    func sessionPage(profile: String, offset: Int, archived: Bool) async throws -> HermesSessionPage {
        pageReads.append((profile, offset))
        let reply = pages[profile]?[offset] ?? HermesSessionPage(rows: [])
        if holdsPages { await withCheckedContinuation { held.append($0) } }
        answeredPages += 1
        if let failure = pageFailure { pageFailure = nil; throw failure }
        if removed.contains(profile) { throw BotFailure.rejected(404) }
        return reply
    }

    func updateSession(_ change: HermesSessionChange, key: String, profile: String) async throws -> String? {
        guard case .unread(let unread) = change else { changes.append(change); return nil }
        unreadWrites.append(UnreadWrite(key: key, profile: profile, unread: unread))
        if holdsUnread { await withCheckedContinuation { held.append($0) } }
        if unreadFails { throw BotFailure.rejected(500) }
        return nil
    }

    func searchSessions(query: String, profile: String, limit: Int) async throws -> [HermesSessionSearchResult] {
        guard attached else { throw BotFailure.stale }
        searches.append((query, profile))
        let reply = searchResults
        if holdsSearch { await withCheckedContinuation { held.append($0) } }
        return reply
    }

    func release() {
        let waiting = held
        held = []
        for continuation in waiting { continuation.resume() }
    }

    func emit(_ type: String) {
        onEvent?(.object(["type": .string(type), "session_id": .string("")]))
    }
}
