import Foundation

/// The approvals waiting in every live session of the JARVIS host, for the Watch. A chat hears
/// only its own session's requests over the gateway; this reads the whole host
/// (`session.active_list`, then `approval.pending` for each session with a turn in flight,
/// whatever the host calls its state), whether or not a chat has it open. Only approvals are
/// read: a question or a password prompt needs text, which the Watch leaves to the phone.
@MainActor
final class AllSessionsRequestWatcher {
    /// The last read, in the Watch's shape. `approval.pending` carries no time, so each request
    /// is dated when it was first seen: that orders the Watch's list and tells an arrival.
    private(set) var requests: [WatchRequest] = []
    private var firstSeen: [String: Date] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// One read through `client`. Never throws: a host that cannot answer leaves the last
    /// reading in place, and a session it cannot ask is skipped. A listed session's `id` is its
    /// runtime id, the only id the approval RPCs take; its stored key rides beside it as
    /// `session_key`, which nothing here resumes.
    func read(via client: any BotTransport) async {
        let live: BotJSON
        do { live = try await client.call(.sessionActiveList) } catch { return }
        var next: [WatchRequest] = []
        var seen: Set<String> = []
        for item in live["sessions"].list ?? [] {
            // As the phone's list does: every row with a turn in flight is asked, whatever the
            // host calls its state, since only some of them say "waiting". One it calls idle
            // has none, and is not.
            guard let sessionID = item["id"].text, !sessionID.isEmpty,
                  item["status"].text != "idle" else { continue }
            let pending: BotJSON
            do { pending = try await client.call(.approvalPending(sessionID: sessionID)) } catch { continue }
            let sessionTitle = item["title"].text ?? sessionID
            for row in pending["approvals"].list ?? [] {
                guard let approval = BotApprovalRequest(row) else { continue }
                let id = WatchRequestID.runtime(sessionID: sessionID, requestID: approval.requestID)
                seen.insert(id)
                if firstSeen[id] == nil { firstSeen[id] = now() }
                next.append(Self.watchRequest(approval, sessionID: sessionID, sessionTitle: sessionTitle,
                                              seen: firstSeen[id]))
            }
        }
        firstSeen = firstSeen.filter { seen.contains($0.key) }
        requests = next
    }

    /// The phone's card in the Watch's shape: the kind above the headline, the command as the
    /// headline with the host's reason under it, and the same choices and scope line the card
    /// offers. At the pin the host files no link approval of its own: a "URL" request is a
    /// command whose whole text is a web address.
    static func watchRequest(_ approval: BotApprovalRequest, sessionID: String, sessionTitle: String,
                              seen: Date?) -> WatchRequest {
        let command = approval.command
        let kind: WatchRequest.Kind
        if approval.patternKeys.contains(where: { $0.hasPrefix("tirith:") }) {
            kind = .securityFinding
        } else if let command, isBareLink(command) {
            kind = .link
        } else {
            kind = .command
        }
        let hasLine = command != nil || approval.toolName != nil
        return WatchRequest(
            id: WatchRequestID.runtime(sessionID: sessionID, requestID: approval.requestID),
            kind: kind,
            title: command ?? approval.toolName ?? approval.consequence ?? "",
            detail: hasLine ? (approval.consequence ?? "") : "",
            subject: approval.toolName ?? approval.patternKeys.first ?? "",
            session: sessionTitle,
            choices: approval.choices.map { WatchRequest.Choice(id: $0.rawValue, label: BotPendingRequestCard.title(for: $0)) },
            footer: approval.scopeLine.map { String($0.characters) },
            createdAt: seen,
            deadline: nil)
    }

    /// A command that is only a web address, which is how the host words a link approval.
    static func isBareLink(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") else { return false }
        return trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }
}
