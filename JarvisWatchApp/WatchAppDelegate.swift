import UserNotifications
import WatchKit

/// The app's one WatchKit delegate, as the phone's `PushAppDelegate`. PushKit and CallKit start
/// here; the bridge's `call/ended` push and notification taps are handed to the model.
final class WatchAppDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        // Set before launch finishes, or the tap that cold-started the app is lost.
        UNUserNotificationCenter.current().delegate = self
        WatchCallCenter.shared.start()
        WatchModel.shared.start()
    }

    /// The bridge's silent push: the phone answered or declined, so a ring for that call stops.
    func didReceiveRemoteNotification(_ userInfo: [AnyHashable: Any],
                                      fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void) {
        if let endedCallID = WatchCallPush.endedCallID(userInfo) {
            WatchCallCenter.shared.callEndedPush(callID: endedCallID)
        }
        completionHandler(.noData)
    }

    /// watchOS wakes the app in the background when the iPhone sends while nothing is showing:
    /// a `WKWatchConnectivityRefreshBackgroundTask`. The message arrives through the link's
    /// delegate and is told like any other; the task is marked done after it had a moment.
    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            let delivery = task as? WKWatchConnectivityRefreshBackgroundTask
            Task { @MainActor in
                // A queued message follows the launch within moments; any other task is done at once.
                if delivery != nil { try? await Task.sleep(for: .seconds(5)) }
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }

    // MARK: Notifications (the conformance is on the class)

    /// A request told while the app is showing: a banner, with a haptic instead of its sound.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // The system does not promise a thread here, so hop rather than assume.
        Task { @MainActor in
            WKInterfaceDevice.current().play(.notification)
            completionHandler([.banner, .list])
        }
    }

    /// The body of a request's notification opens the request; one of its actions answers it.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let requestID = userInfo[RequestNotifications.requestKey] as? String
        let action = response.actionIdentifier
        Task { @MainActor in
            await WatchModel.shared.handleNotification(requestID: requestID, action: action)
            completionHandler()
        }
    }
}
