import CallKit
import Security
import XCTest
@testable import HermesMobile

/// Stands in for CallKit in a test: remembers each start it is asked for, and never answers,
/// so the call stays dialing the way it does until CallKit takes the action.
private final class CallKitStandIn {
    private(set) var starts: [UUID] = []

    func request(_ transaction: CXTransaction, completion: @escaping @Sendable (Error?) -> Void) {
        if let start = transaction.action as? CXStartCallAction { starts.append(start.callUUID) }
    }
}

/// "Call JARVIS" (App Shortcut): a run places the Calls tab's direct call through
/// `CallManager.placeDirectCall`, which asks CallKit for one start and never a second.
@MainActor final class AppIntentCallJarvisTests: XCTestCase {

    /// A manager whose outgoing calls are answered by a stand-in, so no provider or call exists.
    private func makeCalls() -> (CallManager, CallKitStandIn) {
        let callKit = CallKitStandIn()
        return (CallManager(requestingStartWith: callKit.request), callKit)
    }

    func testTheShortcutRunsWithoutOpeningTheApp() {
        XCTAssertFalse(CallJarvisIntent.openAppWhenRun,
                       "The native call screen is the UI: opening the app would cover it")
    }

    func testRunningTheShortcutPlacesTheCallAndNeverASecond() async throws {
        let (calls, callKit) = makeCalls()
        defer { calls.endActiveCall() }
        var intent = CallJarvisIntent()
        intent.calls = calls
        intent.keychainStatus = errSecSuccess // the Keychain after the first unlock

        _ = try await intent.perform()
        XCTAssertEqual(callKit.starts.count, 1)
        XCTAssertEqual(callKit.starts.first, calls.activeCallUUID)
        XCTAssertEqual(calls.callState, "dialing")

        _ = try await intent.perform() // run again while the call is live
        XCTAssertEqual(callKit.starts.count, 1,
                       "One call at a time: a call already live asks for nothing more, and the run ends without an error")
    }

    func testADirectCallWhileOneIsLiveAsksCallKitForNoSecondStart() async {
        let (calls, callKit) = makeCalls()
        defer { calls.endActiveCall() }

        await calls.placeDirectCall()
        XCTAssertEqual(callKit.starts.count, 1)

        await calls.placeDirectCall()
        XCTAssertEqual(callKit.starts.count, 1, "One call at a time: a call already live asks for nothing")
    }

    func testBeforeTheFirstUnlockTheShortcutRefusesAndAsksForNoCall() async {
        let (calls, callKit) = makeCalls()
        var intent = CallJarvisIntent()
        intent.calls = calls
        intent.keychainStatus = errSecInteractionNotAllowed // what the Keychain answers then

        var thrown: Error?
        do { _ = try await intent.perform() } catch { thrown = error }

        XCTAssertEqual((thrown as? CallJarvisRefusal)?.reason, JarvisCallBearerGate.unlockFirstLine,
                       "The run says why it did nothing instead of dialing a call that cannot connect")
        XCTAssertEqual(callKit.starts, [])
        XCTAssertNil(calls.activeCallUUID, "No call is left half-started")
    }
}
