import Security
import XCTest
@testable import HermesMobile

/// Stands in for CallKit in a test: remembers each call it is asked to start, and never answers,
/// so the call stays dialing the way it does until CallKit takes the action.
private final class CallKitStandIn {
    private(set) var starts: [UUID] = []

    func request(_ call: UUID, completion: @escaping @Sendable (Error?) -> Void) { starts.append(call) }
}

/// "Call JARVIS" (App Shortcut). CallKit takes a start only from an app in the foreground: build
/// 111 asked from the background, and every press failed with error 6. So a run now opens the app
/// and queues the call link, and the view layer starts the call from that link, once.
@MainActor final class AppIntentCallJarvisTests: XCTestCase {

    /// The router and the starter are shared singletons, so a pending link or a request one test
    /// leaves behind must not reach the next.
    override func setUp() async throws {
        try await super.setUp()
        AppIntentRouter.shared.pendingDeepLink = nil
        JarvisCallStarter.shared.wantsCall = false
    }

    override func tearDown() async throws {
        AppIntentRouter.shared.pendingDeepLink = nil
        JarvisCallStarter.shared.wantsCall = false
        try await super.tearDown()
    }

    /// A manager whose outgoing calls are answered by a stand-in, so no provider or call exists.
    private func makeCalls() -> (CallManager, CallKitStandIn) {
        let callKit = CallKitStandIn()
        return (CallManager(requestingStartWith: callKit.request), callKit)
    }

    func testTheShortcutOpensTheAppSoCallKitAcceptsTheCall() {
        // Build 111: every press logged "com.apple.CallKit.error.requesttransaction error 6",
        // CallKit refusing the start of an app that was not in the foreground.
        XCTAssertTrue(CallJarvisIntent.openAppWhenRun)
    }

    func testRunningTheShortcutQueuesTheCallLinkAndDialsNothingItself() async throws {
        var intent = CallJarvisIntent()
        intent.keychainStatus = errSecSuccess // the Keychain after the first unlock
        let liveCallBefore = CallManager.shared.activeCallUUID

        _ = try await intent.perform()

        let link = try XCTUnwrap(AppIntentRouter.shared.pendingDeepLink)
        XCTAssertTrue(HermesDeepLink.isCallJarvisURL(link))
        XCTAssertFalse(JarvisCallStarter.shared.wantsCall,
                       "The view layer starts the call from the link, once the app is in front")
        XCTAssertEqual(CallManager.shared.activeCallUUID, liveCallBefore, "The run itself asks CallKit for nothing")
    }

    func testTheCallLinkIsNoNewChatLink() throws {
        let call = try XCTUnwrap(HermesDeepLink.callJarvisURL)
        XCTAssertTrue(HermesDeepLink.isCallJarvisURL(call))
        XCTAssertFalse(HermesDeepLink.isNewChatURL(call))
        XCTAssertFalse(HermesDeepLink.isNewChatVoiceURL(call))
        for chat in [HermesDeepLink.newChatURL, HermesDeepLink.newChatVoiceURL,
                     HermesDeepLink.newChatInProfileURL(profileName: "dev")] {
            XCTAssertFalse(HermesDeepLink.isCallJarvisURL(try XCTUnwrap(chat)))
        }
    }

    func testTheCallLinkStartsExactlyOneCall() async {
        let (calls, callKit) = makeCalls()
        defer { calls.endActiveCall() }
        let starter = JarvisCallStarter()

        starter.request()
        XCTAssertTrue(starter.wantsCall)

        await starter.startIfNone(calls: calls)
        XCTAssertEqual(callKit.starts.count, 1)
        XCTAssertEqual(callKit.starts.first, calls.activeCallUUID)
        XCTAssertEqual(calls.callState, "dialing")
        XCTAssertFalse(starter.wantsCall, "The request is spent by the call it started")

        starter.request() // the Shortcut run again while the call is live
        await starter.startIfNone(calls: calls)
        XCTAssertEqual(callKit.starts.count, 1,
                       "One call at a time: a call already live asks for nothing more")
        XCTAssertFalse(starter.wantsCall, "and the request is still spent, so it cannot ring once that call ends")
    }

    func testADirectCallWhileOneIsLiveAsksCallKitForNoSecondStart() async {
        let (calls, callKit) = makeCalls()
        defer { calls.endActiveCall() }

        await calls.placeDirectCall()
        XCTAssertEqual(callKit.starts.count, 1)

        await calls.placeDirectCall()
        XCTAssertEqual(callKit.starts.count, 1, "One call at a time: a call already live asks for nothing")
    }

    func testBeforeTheFirstUnlockTheRunRefusesAndQueuesNoLink() async {
        var intent = CallJarvisIntent()
        intent.keychainStatus = errSecInteractionNotAllowed // what the Keychain answers then

        var thrown: Error?
        do { _ = try await intent.perform() } catch { thrown = error }

        XCTAssertEqual((thrown as? CallJarvisRefusal)?.reason, JarvisCallBearerGate.unlockFirstLine,
                       "The run says why it did nothing instead of opening the app for a call that cannot connect")
        XCTAssertNil(AppIntentRouter.shared.pendingDeepLink)
    }
}
