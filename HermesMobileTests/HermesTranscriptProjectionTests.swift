import XCTest
@testable import HermesMobile

/// A Hermes session's transcript rows as the chat shows them (`HermesTranscriptProjection`): a
/// reply the host stored more than once shows once, from the row the chat keeps, and two replies
/// that differ never merge.
final class HermesTranscriptProjectionTests: XCTestCase {
    // MARK: Copies of one reply

    /// Three copies of a reply show once, from the active one though an archived copy has a
    /// higher id, and the message keeps that row's id.
    func testAReplyStoredThreeTimesShowsOnceFromItsActiveRow() {
        let rows = [
            row(1, "user", "Ship it", at: 1_790_000_000),
            row(2, "assistant", "On it.", at: 1_790_000_001, active: 0),
            row(3, "assistant", "On it.", at: 1_790_000_001),
            row(4, "assistant", "On it.", at: 1_790_000_001, active: 0)
        ]

        let projected = HermesTranscriptProjection.project(rows, root: "tip")

        XCTAssertEqual(projected.messages.map(\.content), ["Ship it", "On it."])
        XCTAssertEqual(projected.messages.map(\.messageId), ["tip/row-1", "tip/row-3"])
        XCTAssertEqual(projected.messages.map(\.rowID), [1, 3])
        XCTAssertEqual(projected.messages.map(\.isCompacted), [false, false])
    }

    /// With no active copy, or several, the one with the highest id shows.
    func testCopiesKeepTheHighestIDWhenNoneOrSeveralAreActive() {
        let archived = HermesTranscriptProjection.project([
            row(2, "assistant", "Done.", at: 10, active: 0), row(5, "assistant", "Done.", at: 10, active: 0)
        ], root: "tip")
        XCTAssertEqual(archived.messages.map(\.rowID), [5])
        XCTAssertEqual(archived.messages.map(\.isCompacted), [true])

        let active = HermesTranscriptProjection.project([
            row(2, "assistant", "Done.", at: 10), row(5, "assistant", "Done.", at: 10)
        ], root: "tip")
        XCTAssertEqual(active.messages.map(\.rowID), [5])
    }

    /// A prompt the host stored twice is one prompt too, so a later rewind names the row kept.
    func testAPromptStoredTwiceShowsOnce() {
        let projected = HermesTranscriptProjection.project([
            row(1, "user", "Second", at: 10), row(7, "user", "Second", at: 10), row(2, "assistant", "Done.", at: 11)
        ], root: "tip")

        XCTAssertEqual(projected.messages.map(\.messageId), ["tip/row-7", "tip/row-2"])
        XCTAssertEqual(projected.messages.map(HermesTranscriptProjection.isTurnBoundary), [true, false])
    }

    /// A `display_order` is the host's own word that two rows are one reply, whatever their
    /// timestamps.
    func testRowsWithOneDisplayOrderMergeThoughTheirTimestampsDiffer() {
        let projected = HermesTranscriptProjection.project([
            row(2, "assistant", "Done.", at: 10, order: 7), row(3, "assistant", "Done.", at: 12, order: 7)
        ], root: "tip")

        XCTAssertEqual(projected.messages.map(\.rowID), [3])
    }

    // MARK: What is not one reply

    /// Two replies that share a `display_order` stay apart while their role or their text differs.
    func testRepliesThatShareADisplayOrderStayApartWhenRoleOrTextDiffers() {
        let projected = HermesTranscriptProjection.project([
            row(2, "assistant", "First.", order: 4), row(3, "assistant", "Second.", order: 4),
            row(4, "user", "Noted.", order: 5), row(5, "assistant", "Noted.", order: 5)
        ], root: "tip")

        XCTAssertEqual(projected.messages.map(\.rowID), [2, 3, 4, 5])
    }

    /// Rows without a `display_order` are one reply only when their timestamps agree and neither
    /// declares a tool call: the same words at two times are two replies, as a host that dates
    /// every row its own way stores them.
    func testRowsWithoutADisplayOrderNeedOneTimestampAndNoToolCallToMerge() {
        let projected = HermesTranscriptProjection.project([
            row(2, "assistant", "Done.", at: 10), row(3, "assistant", "Done.", at: 11),
            row(4, "assistant", "Let me look.", at: 20), row(5, "assistant", "Let me look.", at: 20, calls: ["call_5"])
        ], root: "tip")

        XCTAssertEqual(projected.messages.map(\.rowID), [2, 3, 4, 5])
    }

    // MARK: The rest of a duplicated turn

    /// The tool rows and the thoughts of a turn the host stored twice still group as before:
    /// the thought before the reply it rides, the tool rows before the reply that follows them,
    /// named by the call a copy declared, and each thought once.
    func testToolRowsAndThoughtsOfADuplicatedTurnStillGroup() {
        let projected = HermesTranscriptProjection.project([
            row(1, "user", "List the files", at: 1),
            row(2, "assistant", "Let me check.", at: 2, order: 9, thought: "Look first.", calls: ["call_3"]),
            row(6, "assistant", "Let me check.", at: 2, active: 0, order: 9, thought: "Look first.", calls: ["call_3"]),
            tool(3, call: "call_3", name: "terminal", output: "{\"output\": \"a.txt\"}"),
            row(4, "assistant", "Three files.", at: 4, order: 10),
            row(7, "assistant", "Three files.", at: 4, active: 0, order: 10)
        ], root: "tip")

        XCTAssertEqual(projected.messages.map(\.rowID), [1, 2, 4])
        XCTAssertEqual(projected.reasoningGroups.map(\.id), ["tip/row-2/reasoning"])
        XCTAssertEqual(projected.reasoningGroups.map(\.anchorMessageID), ["tip/row-2"])
        XCTAssertEqual(projected.reasoningGroups.map(\.text), ["Look first."], "a copy adds no second thought")
        XCTAssertEqual(projected.toolCallGroups.map(\.id), ["tip/row-3/tools"])
        XCTAssertEqual(projected.toolCallGroups.map(\.anchorMessageID), ["tip/row-4"])
        XCTAssertEqual(projected.toolCallGroups.first?.toolCalls.map(\.name), ["terminal"], "named by the call a copy declared")
    }

    // MARK: Fixture

    /// One display row as `GET /api/sessions/{id}/messages` returns it: live and dated by its id,
    /// and without a `display_order`, a thought or tool calls unless given.
    private func row(_ id: Int, _ role: String, _ content: String, at timestamp: Double? = nil, active: Int = 1,
                     order: Int? = nil, thought: String? = nil, calls: [String]? = nil) -> BotJSON {
        var fields: [String: BotJSON] = [
            "id": .number(Double(id)), "session_id": .string("tip"), "role": .string(role), "content": .string(content),
            "timestamp": .number(timestamp ?? 1_790_000_000 + Double(id)), "active": .number(Double(active)),
            "compacted": .number(active == 1 ? 0 : 1), "display_order": .null, "reasoning": .null, "tool_calls": .null
        ]
        if let order { fields["display_order"] = .number(Double(order)) }
        if let thought { fields["reasoning"] = .string(thought) }
        if let calls {
            fields["tool_calls"] = .array(calls.map { call in
                .object(["id": .string(call), "type": .string("function"),
                         "function": .object(["name": .string("terminal"), "arguments": .string("{}")])])
            })
        }
        return .object(fields)
    }

    /// One `tool` row answering call `call`.
    private func tool(_ id: Int, call: String, name: String, output: String) -> BotJSON {
        .object(["id": .number(Double(id)), "session_id": .string("tip"), "role": .string("tool"), "content": .string(output),
                 "timestamp": .number(Double(id)), "active": .number(1), "tool_call_id": .string(call), "tool_name": .string(name)])
    }
}
