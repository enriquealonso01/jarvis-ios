import Foundation

extension WatchRequest.Kind {
    /// The label above a request, whichever side filed it.
    var label: String {
        switch self {
        case .approval: return String(localized: "Approval")
        case .action: return String(localized: "Action")
        case .command: return String(localized: "Command")
        case .link: return String(localized: "Link")
        case .securityFinding: return String(localized: "Security check")
        }
    }
}

extension WatchCallState {
    /// The phone's words for its call, in the owner's language.
    var label: String {
        switch state {
        case "ringing": return String(localized: "Ringing")
        case "connecting": return String(localized: "Connecting")
        case "active": return String(localized: "Connected")
        case "active · speaking": return String(localized: "Speaking")
        case let other where other.hasPrefix("active · "): return String(localized: "Working")
        default: return state
        }
    }
}

extension WatchRequestsStore.Fate {
    /// One line for what became of an answer sent from here.
    var line: String {
        switch self {
        case .sending: return String(localized: "Sending…")
        case .held(let note): return note
        case .refused(let reason): return reason
        }
    }
}
