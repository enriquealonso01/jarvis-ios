import UIKit
import UserNotifications

/// The app's one UIKit delegate. SwiftUI has no scene-level hook for APNs device tokens or
/// notification taps, so this delegate hands tokens to `PushRegistrar`, relay taps to
/// `PushNotificationRouter`, and local run alert taps to
/// `ResponseCompletionNotificationRequest`. It also gives the scene `AppLockSceneDelegate`.
/// It also supplies the recording-only iPhone orientation policy.
final class PushAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ComposerDictationLease.supportedOrientations(for: window)
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Set before launch finishes, or the tap that cold-started the app is lost.
        UNUserNotificationCenter.current().delegate = self
        MainActor.assumeIsolated {
            PushRegistrar.shared?.refreshOnLaunch()
            // JARVIS calls: which media stack this launch uses (`/voice/config`, 3 s), then PushKit
            // VoIP registration (CallManager reports every push to CallKit).
            JarvisCallMediaFlag.loadAtLaunch()
            CallManager.shared.registerVoIP()
            // The Apple Watch's relay: reads, voice notes, answers and call steering.
            PhoneWatchLink.shared.start()
        }
        return true
    }

    /// SwiftUI still builds the scene and its window; the extra delegate adds the app lock's
    /// window above it (#885).
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = AppLockSceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        MainActor.assumeIsolated {
            PushRegistrar.shared?.didRegisterForRemoteNotifications(deviceToken: deviceToken)
            // The same token goes to the approvals bridge, which sends its own alerts.
            JarvisApprovalsStore.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        MainActor.assumeIsolated { PushRegistrar.shared?.didFailToRegisterForRemoteNotifications(error: error) }
    }

    /// A relay push that arrives while the app is open shows as a banner, except the
    /// open conversation's quiet kinds (`PushPresence`).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        Task { @MainActor in
            // An approval push banners over the app: the list reads again, and the Watch's
            // snapshot with it, rather than at the next cadence tick.
            if JarvisApprovalsPush.isApproval(userInfo) {
                Task {
                    await JarvisApprovalsStore.shared.refresh()
                    await PhoneWatchLink.shared.refresh(force: true)
                }
                completionHandler([.banner, .list, .sound, .badge])
                return
            }
            completionHandler(PushPresence.presentation(
                userInfo: userInfo, viewer: PushPresence.shared.viewer, pairings: Self.configuredPairings() ?? [:]))
        }
    }

    /// A tapped banner queues the conversation deep link on `AppIntentRouter`, which
    /// `ContentView` drains on cold and warm launch alike. A local run alert names its
    /// server by hash and needs no pairing; a relay banner needs its pairing.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        let userInfo = response.notification.request.content.userInfo
        // The system does not promise a thread here, so hop rather than assume.
        Task { @MainActor in
            // An approval notification opens the Approvals page, cold start included.
            if JarvisApprovalsPush.isApproval(userInfo) {
                AppIntentRouter.shared.requestDeepLink(HermesDeepLink.approvalsURL)
                completionHandler()
                return
            }
            let activeServer = ServerRegistry.shared.activeServerID.flatMap(URL.init(string:))
            if let destination = PushNotificationRouter.localAlertLink(userInfo: userInfo,
                                                                       servers: ServerRegistry.shared.servers) {
                AppIntentRouter.shared.requestDeepLink(destination)
            } else if let pairings = Self.configuredPairings(),
                      let link = PushNotificationRouter.link(userInfo: userInfo, pairings: pairings,
                                                             servers: ServerRegistry.shared.servers,
                                                             activeServer: activeServer) {
                AppIntentRouter.shared.requestDeepLink(link)
            }
            completionHandler()
        }
    }

    /// Stored pairings for servers still configured; nil when the Keychain can't be read.
    @MainActor private static func configuredPairings() -> [URL: PushPairing]? {
        guard let stored = try? KeychainPushPairingStore()?.allPairings() else { return nil }
        let configured = Set(ServerRegistry.shared.servers.map(\.id))
        return stored.filter { configured.contains($0.key.absoluteString) }
    }
}
