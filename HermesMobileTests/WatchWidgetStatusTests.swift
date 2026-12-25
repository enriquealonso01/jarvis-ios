import XCTest
@testable import HermesMobile

/// What the Watch's Smart Stack widget shows and where a tap lands (`WatchWidgetStatus`), and the
/// `jarvis-watch://` links it uses (`WatchDeepLink`). The widget extension reads the counts from
/// the App Group the Watch app writes them to; the types are Foundation, so the phone tests them.
final class WatchWidgetStatusTests: XCTestCase {

    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let suite = "WatchWidgetStatusTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        addTeardownBlock { [suite] in UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    func testTheCountsSurviveTheAppGroupAndTheWidgetSeesWhatTheAppWrote() {
        let status = WatchWidgetStatus(requests: 2, notesWaiting: 1, chatTitle: "Plan", lastLine: "Shipped.")
        XCTAssertFalse(status.isEmpty)
        status.save(to: defaults)
        XCTAssertEqual(WatchWidgetStatus.load(from: defaults), status)

        // Nothing waits: the calm placeholder.
        WatchWidgetStatus().save(to: defaults)
        XCTAssertTrue(WatchWidgetStatus.load(from: defaults).isEmpty)
    }

    func testATapOpensTheRequestsWhenSomeWaitElseTheQuickNoteElseHome() {
        XCTAssertEqual(WatchWidgetStatus(requests: 1, notesWaiting: 3).destination, .requests,
                       "A widget has one tap, and requests come first")
        XCTAssertEqual(WatchWidgetStatus(requests: 2).destination, .requests)
        XCTAssertEqual(WatchWidgetStatus(notesWaiting: 1).destination, .note,
                       "Notes waiting for the iPhone: the quick note, which opens on the microphone")
        XCTAssertEqual(WatchWidgetStatus().destination, .home, "Nothing waits: home")
    }

    func testWithNothingWaitingTheWidgetShowsJarvissLastLineAndOpensItsChat() {
        let quiet = WatchWidgetStatus(chatTitle: "Plan", lastLine: "Shipped.")
        XCTAssertEqual(quiet.face, .lastLine)
        XCTAssertEqual(quiet.destination, .chat)

        let busy = WatchWidgetStatus(requests: 1, chatTitle: "Plan", lastLine: "Shipped.")
        XCTAssertEqual(busy.face, .counts, "What waits for the owner comes first")
        XCTAssertEqual(WatchWidgetStatus(chatTitle: "Plan").face, .calm, "A chat not read yet has no line to show")
    }

    func testTheRoundWidgetCountsWhatWaitsAndIsTheMicrophoneOtherwise() {
        XCTAssertEqual(WatchWidgetStatus(requests: 2, notesWaiting: 1).waiting, 3)
        XCTAssertEqual(WatchWidgetStatus(requests: 2, notesWaiting: 1).circularDestination, .requests)
        XCTAssertEqual(WatchWidgetStatus(lastLine: "Shipped.").circularDestination, .note, "It shows a microphone, so it opens one")
    }

    func testWithoutTheAppGroupTheDefaultsAreTheAppsOwnSoNothingReadsNil() {
        // The test host's Info.plist names no Watch App Group: a suite of its own, never a crash.
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: WatchWidgetStatus.groupKey))
        XCTAssertTrue(WatchWidgetStatus.sharedDefaults() === UserDefaults.standard)
    }

    // MARK: Links

    func testALinkNamesItsScreenAndSurvivesTheScheme() {
        for link in [WatchDeepLink.home, .requests, .note, .ask, .chat] {
            XCTAssertEqual(WatchDeepLink(url: link.url), link)
        }
        XCTAssertEqual(WatchDeepLink.requests.url.absoluteString, "jarvis-watch://requests")
        XCTAssertEqual(WatchDeepLink.note.url.absoluteString, "jarvis-watch://note")
        XCTAssertEqual(WatchDeepLink.home.url.absoluteString, "jarvis-watch://home")
    }

    func testAnotherSchemeOrAnUnknownPlaceOpensNothing() {
        XCTAssertNil(WatchDeepLink(url: URL(string: "jarvis://requests")!))
        XCTAssertNil(WatchDeepLink(url: URL(string: "https://jarvis-watch/requests")!))
        XCTAssertNil(WatchDeepLink(url: URL(string: "jarvis-watch://teleport")!))
        XCTAssertEqual(WatchDeepLink(url: URL(string: "JARVIS-WATCH://REQUESTS")!), .requests, "Schemes and hosts are case-insensitive")
    }

    func testACallHoldsTheWristSoATapOpensNothingAndIsNotKeptForAfterIt() {
        // Ringing, taken here or followed from the phone: the Action button's rule is a widget
        // tap's too. Kept, the tap would write the note screen under the call, and open the microphone
        // by itself minutes later, when the call ended and that screen appeared.
        for link in [WatchDeepLink.home, .requests, .note, .ask, .chat] {
            XCTAssertNil(link.opening(onCall: true), "The stack stays as it is, and no microphone opens")
            XCTAssertEqual(link.opening(onCall: false), link)
        }
    }

    func testNoWayInEndsInNothing() {
        // Under a call nothing opens, and Home says so.
        for link in [WatchDeepLink.home, .requests, .note, .ask, .chat] {
            XCTAssertEqual(link.entry(hasChat: true, onCall: true), .heldByCall)
            XCTAssertEqual(link.entry(hasChat: false, onCall: true), .heldByCall)
        }
        // With no chat marked the note and Ask JARVIS still open: each makes a new chat.
        XCTAssertEqual(WatchDeepLink.note.entry(hasChat: false, onCall: false), .note)
        XCTAssertEqual(WatchDeepLink.ask.entry(hasChat: false, onCall: false), .ask)
        XCTAssertEqual(WatchDeepLink.note.entry(hasChat: true, onCall: false), .note)
        // A chat that is not there is said, not a blank Home.
        XCTAssertEqual(WatchDeepLink.chat.entry(hasChat: false, onCall: false), .noChatToOpen)
        XCTAssertEqual(WatchDeepLink.chat.entry(hasChat: true, onCall: false), .chat)
        XCTAssertEqual(WatchDeepLink.requests.entry(hasChat: false, onCall: false), .requests)
        XCTAssertEqual(WatchDeepLink.home.entry(hasChat: false, onCall: false), .home)
    }

    func testAPlaceAControlLeftForTheAppOpensOnceAndOnlyWhileFresh() {
        let tapped = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(WatchPendingEntry.take(from: defaults, now: tapped), "Nothing waits")

        WatchPendingEntry.hold("note", at: tapped, in: defaults)
        XCTAssertEqual(WatchPendingEntry.take(from: defaults, now: tapped.addingTimeInterval(2)), "note")
        XCTAssertNil(WatchPendingEntry.take(from: defaults, now: tapped.addingTimeInterval(3)), "It leaves once")

        // Kept too long it would open the microphone by itself at the app's next opening.
        WatchPendingEntry.hold("ask", at: tapped, in: defaults)
        XCTAssertNil(WatchPendingEntry.take(from: defaults, now: tapped.addingTimeInterval(WatchPendingEntry.life + 1)))
        XCTAssertNil(WatchPendingEntry.take(from: defaults, now: tapped.addingTimeInterval(1)), "A stale place is gone, not waiting")

        // A clock that moved back does not make an old place fresh.
        WatchPendingEntry.hold("requests", at: tapped, in: defaults)
        XCTAssertNil(WatchPendingEntry.take(from: defaults, now: tapped.addingTimeInterval(-5)))
    }

    func testTraceLinesWaitInTheAppGroupOldestFirstAndLeaveOnce() {
        for index in 0..<(WatchTraceInbox.limit + 5) { WatchTraceInbox.append("line \(index)", to: defaults) }
        let lines = WatchTraceInbox.drain(defaults)
        XCTAssertEqual(lines.count, WatchTraceInbox.limit, "The oldest give way, so the inbox cannot grow without end")
        XCTAssertEqual(lines.first, "line 5")
        XCTAssertEqual(lines.last, "line \(WatchTraceInbox.limit + 4)")
        XCTAssertEqual(WatchTraceInbox.drain(defaults), [], "A line leaves once")

        let stamped = WatchTraceInbox.stamped("entry button=mic", at: Date(timeIntervalSince1970: 0), process: "app")
        XCTAssertTrue(stamped.hasSuffix(" app: entry button=mic"), stamped)
    }
}
