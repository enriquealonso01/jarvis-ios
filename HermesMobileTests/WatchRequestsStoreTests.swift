import XCTest
@testable import HermesMobile

/// The Watch's one list of requests (`WatchRequestsStore`): newest first, an answered request
/// stays gone, and a refused answer keeps the request with the phone's sentence.
final class WatchRequestsStoreTests: XCTestCase {

    private func request(_ id: String, at seconds: TimeInterval?) -> WatchRequest {
        WatchRequest(id: id, kind: .command, title: id, detail: "", subject: "", session: "Research",
                     choices: [], footer: nil, createdAt: seconds.map(Date.init(timeIntervalSince1970:)), deadline: nil)
    }

    func testTheListIsNewestFirstAndAnAnsweredRequestStaysGone() {
        var store = WatchRequestsStore()
        store.apply([request("old", at: 10), request("new", at: 20)])
        XCTAssertEqual(store.requests.map(\.id), ["new", "old"])

        store.markSending("old")
        XCTAssertEqual(store.fates["old"], .sending)
        store.settle("old", with: .sent)
        XCTAssertEqual(store.requests.map(\.id), ["new"])

        // A snapshot the phone wrote before that answer landed still lists it.
        store.apply([request("old", at: 10), request("new", at: 20)])
        XCTAssertEqual(store.requests.map(\.id), ["new"])
        XCTAssertEqual(store.arrivals(in: [request("old", at: 10)]), [], "And it is not new again either")
        store.settle("new", with: .resolvedElsewhere)
        XCTAssertTrue(store.requests.isEmpty)
    }

    func testARefusedAnswerKeepsTheRequestWithThePhoneSentence() {
        var store = WatchRequestsStore()
        store.apply([request("r", at: nil)])

        store.settle("r", with: .failed("This phone's key is not registered"))
        XCTAssertEqual(store.requests.map(\.id), ["r"], "Nothing was sent, so there is still something to answer")
        XCTAssertEqual(store.fates["r"], .refused("This phone's key is not registered"))

        store.settle("r", with: .uncertain("No verdict came back"))
        XCTAssertEqual(store.fates["r"], .refused("No verdict came back"), "No verdict is not a sent answer")

        store.hold("r", note: "iPhone not in reach.")
        XCTAssertEqual(store.fates["r"], .held("iPhone not in reach."))
        store.apply([])
        XCTAssertNil(store.fates["r"], "A request answered elsewhere takes its sentence with it")
    }

    func testArrivalsAreTheRequestsThisWatchHasNotSeen() {
        var store = WatchRequestsStore()
        XCTAssertEqual(store.arrivals(in: [request("a", at: 10), request("b", at: 20)]).map(\.id), ["b", "a"])

        store.apply([request("a", at: 10), request("b", at: 20)])
        XCTAssertEqual(store.arrivals(in: [request("a", at: 10), request("c", at: 30)]).map(\.id), ["c"])

        store.settle("b", with: .sent)
        store.apply([request("a", at: 10), request("c", at: 30)])
        XCTAssertEqual(store.arrivals(in: [request("a", at: 10), request("b", at: 20), request("c", at: 30)]), [],
                       "Neither what is shown nor what was answered here rings the wrist again")
    }

    func testTheListSurvivesALaunch() {
        var store = WatchRequestsStore()
        store.apply([request("a", at: 10)])
        store.settle("a", with: .sent)
        store.apply([request("b", at: 20)])
        store.hold("b", note: "iPhone not in reach.")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store.save(to: url)
        let restored = WatchRequestsStore.load(from: url)
        XCTAssertEqual(restored?.requests.map(\.id), ["b"])
        XCTAssertEqual(restored?.fates["b"], .held("iPhone not in reach."))
        XCTAssertEqual(restored?.arrivals(in: [request("a", at: 10)]), [], "The answered ones are remembered too")
    }
}
