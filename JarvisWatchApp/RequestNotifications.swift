import Foundation
import UserNotifications

/// How a request waiting for the owner is told on the Watch: a local notification whose
/// actions are the request's own choices, so an answer is one tap.
enum RequestNotifications {
    private static let categoryPrefix = "jarvis.request."
    /// The `userInfo` key naming the request a notification is about.
    static let requestKey = "request"
    /// The choice id that refuses a request, on the box and in the runtime alike.
    private static let denyChoice = "deny"

    /// The system shows an action per choice, under a category named by them.
    static func categoryID(for request: WatchRequest) -> String {
        categoryPrefix + request.choices.map(\.id).joined(separator: ".")
    }

    static func category(for request: WatchRequest) -> UNNotificationCategory {
        let actions = request.choices.map { choice in
            UNNotificationAction(identifier: choice.id, title: choice.label,
                                 options: choice.id == denyChoice ? [.destructive] : [.authenticationRequired])
        }
        return UNNotificationCategory(identifier: categoryID(for: request), actions: actions,
                                      intentIdentifiers: [], options: [])
    }

    /// Tells of a request that just arrived.
    static func post(_ request: WatchRequest) {
        let content = UNMutableNotificationContent()
        content.title = request.kind.label
        content.body = request.title.isEmpty ? request.session : request.title
        content.categoryIdentifier = categoryID(for: request)
        content.userInfo = [requestKey: request.id]
        content.sound = .default
        let notification = UNNotificationRequest(identifier: categoryPrefix + request.id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(notification, withCompletionHandler: nil)
    }

    /// Tells how an answer given from a notification went. Nil is that it could not leave.
    static func postOutcome(_ outcome: WatchAnswerOutcome?, title: String) {
        let body: String
        switch outcome {
        case .sent: body = String(localized: "Answer sent.")
        case .resolvedElsewhere: body = String(localized: "Already answered elsewhere.")
        case .failed(let reason): body = String(localized: "Not sent: \(reason)")
        case .uncertain(let reason): body = reason
        case nil: body = String(localized: "iPhone not in reach — answer on iPhone.")
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil),
                                               withCompletionHandler: nil)
    }
}
