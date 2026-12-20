import XCTest
@testable import HermesMobile

/// The Watch's requests come from every live session of the host, whether or not a chat has it
/// open (`AllSessionsRequestWatcher`): `session.active_list` lists the live sessions, and each
/// one's `approval.pending`, asked whatever its status, says on what.
@MainActor
final class AllSessionsRequestWatcherTests: XCTestCase {

    private let server = URL(string: "https://jarvis.test")!

    private func connection() -> BotConnection {
        BotConnection(id: UUID(), name: "JARVIS", address: server, username: "enrique",
                      password: "secret", hermesVersion: nil, installID: nil, headers: nil, oauth: nil)
    }

    /// `approval.pending`'s reply for `rows`.
    private func pending(_ rows: [[String: BotJSON]]) -> BotSocketHost.Reply {
        .init(result: .object(["approvals": .array(rows.map(BotJSON.object))]))
    }

    private static let command: [String: BotJSON] = [
        "request_id": .string("r-1"), "command": .string("rm -rf build"),
        "description": .string("Deletes the build folder"), "pattern_keys": .array([.string("recursive delete")]),
        "tool_name": .string("terminal"), "choices": .array([.string("once"), .string("session"), .string("deny")]),
    ]

    /// A link approval, as the host words one: a command that is only a web address.
    private static let link: [String: BotJSON] = ["request_id": .string("r-2"),
                                                  "command": .string("https://x.test/a?b=1")]

    /// A host with sessions nobody has open a chat to: `s-7` ("Research") waits on a command
    /// approval, `s-8` ("Errands") is still working and waits on a link approval, and `s-9`
    /// ("Done") is idle and asks nothing. As the host lists a live session, `id` is its
    /// runtime id and `session_key` its stored key, two different values: the approvals are
    /// asked by the first, the only id `approval.pending` takes. Every session asked answers
    /// with the command until a test scripts otherwise.
    private func host() -> BotSocketHost {
        let host = BotSocketHost()
        host.always("session.active_list", .init(result: .object(["sessions": .array([
            .object(["id": .string("s-7"), "session_key": .string("20261112_160419_ce1fd0"),
                     "title": .string("Research"), "status": .string("waiting")]),
            .object(["id": .string("s-8"), "session_key": .string("20261112_160419_beef01"),
                     "title": .string("Errands"), "status": .string("working")]),
            .object(["id": .string("s-9"), "session_key": .string("20261112_160419_cafe02"),
                     "title": .string("Done"), "status": .string("idle")]),
        ])])))
        host.always("approval.pending", pending([Self.command]))
        return host
    }

    private static let seen = Date(timeIntervalSince1970: 1_794_500_000)

    func testARequestFromAChatNobodyHasOpenIsOnTheWatchList() async throws {
        let host = host()
        // The first two asks, in list order: the waiting session's command, then the working
        // session's own request. The idle session is never asked, so never answers.
        host.next("approval.pending", pending([Self.command]))
        host.next("approval.pending", pending([Self.link]))
        let watcher = AllSessionsRequestWatcher(now: { Self.seen })
        let client = BotClient(http: host.connection(connection()))
        defer { client.close() }
        try await client.connect()
        await watcher.read(via: client)

        XCTAssertEqual(watcher.requests.map(\.id), [WatchRequestID.runtime(sessionID: "s-7", requestID: "r-1"),
                                                    WatchRequestID.runtime(sessionID: "s-8", requestID: "r-2")],
                       "A request from a session the host shows as working reaches the Watch too")
        let request = try XCTUnwrap(watcher.requests.first)
        XCTAssertEqual(request.kind, .command)
        XCTAssertEqual(request.title, "rm -rf build")
        XCTAssertEqual(request.detail, "Deletes the build folder")
        XCTAssertEqual(request.subject, "terminal")
        XCTAssertEqual(request.session, "Research")
        XCTAssertEqual(request.createdAt, Self.seen, "Dated when first seen: the host's list carries no time")
        XCTAssertEqual(request.choices.map(\.id), ["once", "session", "deny"], "The host's own choices, in its order")
        XCTAssertEqual(request.choices.map(\.label),
                       [BotPendingRequestCard.title(for: .once), BotPendingRequestCard.title(for: .session),
                        BotPendingRequestCard.title(for: .deny)], "Under the words the phone's card uses")
        let working = try XCTUnwrap(watcher.requests.last)
        XCTAssertEqual(working.kind, .link)
        XCTAssertEqual(working.session, "Errands")

        let asked = host.requests.filter { $0["method"].text == "approval.pending" }
        XCTAssertEqual(asked.map { $0["params"]["session_id"].text }, ["s-7", "s-8"],
                       "Every live session with a turn in flight is asked, by its runtime id: "
                       + "not the idle one, and not the stored key, a 4001")
    }

    func testAKindIsReadFromTheHostsOwnWords() throws {
        func kind(_ row: [String: BotJSON]) throws -> WatchRequest.Kind {
            AllSessionsRequestWatcher.watchRequest(try XCTUnwrap(BotApprovalRequest(.object(row))),
                                                   sessionID: "s-7", sessionTitle: "Research", seen: nil).kind
        }
        XCTAssertEqual(try kind(["request_id": .string("r-1"), "command": .string("open https://x.test/a"),
                                 "pattern_keys": .array([.string("tirith:shortened_url")])]), .securityFinding)
        XCTAssertEqual(try kind(["request_id": .string("r-2"), "command": .string("https://x.test/a?b=1")]), .link)
        XCTAssertEqual(try kind(["request_id": .string("r-3"), "command": .string("curl https://x.test/a")]), .command,
                       "A link inside a command is a command")
    }

    func testAHostThatCannotAnswerLeavesTheLastReading() async throws {
        let host = host()
        let watcher = AllSessionsRequestWatcher()
        let client = BotClient(http: host.connection(connection()))
        defer { client.close() }
        try await client.connect()
        await watcher.read(via: client)
        XCTAssertEqual(watcher.requests.count, 2)

        host.always("session.active_list", .init(error: -32000, message: "gone"))
        await watcher.read(via: client)
        XCTAssertEqual(watcher.requests.count, 2, "A failed read is not an empty list")
    }

    func testARequestKeepsItsFirstSeenDateUntilItLeaves() async throws {
        var now = Self.seen
        let host = host()
        let watcher = AllSessionsRequestWatcher(now: { now })
        let client = BotClient(http: host.connection(connection()))
        defer { client.close() }
        try await client.connect()

        await watcher.read(via: client)
        XCTAssertEqual(watcher.requests.first?.createdAt, Self.seen)
        now = Self.seen.addingTimeInterval(60)
        await watcher.read(via: client)
        XCTAssertEqual(watcher.requests.first?.createdAt, Self.seen, "Not new on every read")

        host.always("approval.pending", pending([]))
        await watcher.read(via: client)
        XCTAssertTrue(watcher.requests.isEmpty)
        host.always("approval.pending", pending([Self.command]))
        await watcher.read(via: client)
        XCTAssertEqual(watcher.requests.first?.createdAt, now, "Back after leaving: a new arrival")
    }
}
