import Foundation
import Observation

/// The "Call JARVIS" Shortcut's hand-off to the view layer. CallKit takes a start only from an app
/// in the foreground: asked by a run that stayed in the background it failed with
/// `CXErrorCodeRequestTransactionError.invalidAction` (error 6) on every press (build 111). So the
/// intent brings the app forward and queues `HermesDeepLink.callJarvisURL`; `ContentView` turns
/// that link into `request()` and starts the call once the app is active. The native call screen
/// is the UI: nothing is presented for it.
@MainActor
@Observable
final class JarvisCallStarter {
    static let shared = JarvisCallStarter()

    /// The user asked for a call. The view layer spends it: `startIfNone` clears it.
    var wantsCall = false

    func request() {
        wantsCall = true
    }

    /// Places the Calls tab's direct call and clears the request. With a call already live it
    /// places none: one call at a time, and a second press mid-call asks for nothing.
    func startIfNone(calls: CallManager) async {
        await calls.placeDirectCall()
        wantsCall = false
    }
}
