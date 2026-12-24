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
        // tap's too. Kept, the tap would write the note screen under the call, and open dictation
        // by itself minutes later, when the call ended and that screen appeared.
        for link in [WatchDeepLink.home, .requests, .note, .ask, .chat] {
            XCTAssertNil(link.opening(onCall: true), "The stack stays as it is, and no dictation is asked for")
            XCTAssertEqual(link.opening(onCall: false), link)
        }
    }
}
