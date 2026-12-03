import XCTest
@testable import HermesMobile

final class ChatMarkerMessageClassifierTests: XCTestCase {
    // MARK: - Context compaction

    func testBracketedCompactionPrefixMatches() {
        let message = makeMessage(role: "user", content: "[Context compaction] Summary of earlier conversation…")
        XCTAssertEqual(ChatMarkerMessageClassifier.classify(message), .contextCompaction)
    }

    func testUnbracketedCompactionPrefixMatches() {
        let message = makeMessage(role: "assistant", content: "Context compaction: the prior history was summarized.")
        XCTAssertEqual(ChatMarkerMessageClassifier.classify(message), .contextCompaction)
    }

    func testToolRoleNeverMatches() {
        let message = makeMessage(role: "tool", content: "[context compaction] details")
        XCTAssertNil(ChatMarkerMessageClassifier.classify(message))
    }

    func testNonMarkerTextStartingWithContextDoesNotMatch() {
        let message = makeMessage(role: "user", content: "Context windows are interesting — explain compaction.")
        XCTAssertNil(ChatMarkerMessageClassifier.classify(message))
    }

    // MARK: - Preserved task list

    func testPreservedTaskListPrefixMatchesForUserRole() {
        let message = makeMessage(
            role: "user",
            content: "[Your active task list was preserved across context compression]\n1. Do the thing"
        )
        XCTAssertEqual(ChatMarkerMessageClassifier.classify(message), .preservedTaskList)
    }

    func testPreservedTaskListPrefixDoesNotMatchNonUserRoles() {
        let message = makeMessage(
            role: "assistant",
            content: "[Your active task list was preserved across context compression] tasks"
        )
        XCTAssertNil(ChatMarkerMessageClassifier.classify(message))
    }

    // MARK: - Plain messages

    // MARK: - Card body

    func testCardBodyStripsPreservedTaskListMarker() {
        let body = ChatMarkerMessageClassifier.cardBody(
            for: .preservedTaskList,
            content: "[Your active task list was preserved across context compression]\n1. First task\n2. Second task"
        )
        XCTAssertEqual(body, "1. First task\n2. Second task")
    }

    // MARK: - Turns the system wrote (JARVIS)

    func testATurnTheSystemWroteIsANoteAndNeverTheUsersBubble() {
        let written: [(String, JarvisAutomationNote)] = [
            ("[IMPORTANT: Background process proc_8e508abd00ee completed normally (exit code 0).\nCommand: ios-ci-wait 38", .backgroundProcess),
            ("[Continuing toward your standing goal]\nGoal: ship the build", .goalContinuation),
            ("[STILL IN PROGRESS \u{2014} this is the active request, restated after the compaction boundary]", .restatedRequest),
            ("[APPROVAL A-1054] Enrique answered on the Approvals page.", .approvalAnswer),
            ("[Cronjob \"krendora-ads-6pm-daily\" output \u{2014} scheduled job, not the user.]", .scheduledJob),
            ("[Cron delivery: Breck Ski Season Watch]\nLooking promising", .scheduledJob)
        ]
        for (text, note) in written {
            XCTAssertEqual(ChatMarkerMessageClassifier.classify(makeMessage(role: "user", content: text)), .automation(note), text)
        }
        // The host's own mark is enough, whatever the text opens with.
        let marked = ChatMessage(role: "user", content: "Job finished.", timestamp: nil, messageId: "m", displayKind: "process_complete")
        XCTAssertEqual(ChatMarkerMessageClassifier.classify(marked), .automation(.backgroundProcess))
    }

    func testWhatTheUserWroteStaysTheirs() {
        let typed = [
            "[draft] can you look at this?",
            "[Replying to your previous message: \"Sir, 7 o'clock\"]\n\nRemind me tomorrow at 9 am please",
            "[The user attached an image: dashboard.png]",
            "Continuing toward the goal we set yesterday"
        ]
        for text in typed {
            XCTAssertNil(ChatMarkerMessageClassifier.classify(makeMessage(role: "user", content: text)), text)
        }
        // A steer is the user's own words inside the host's wrapper.
        let steer = ChatMessage(role: "user", content: "Why are you taking so long?", timestamp: nil, messageId: "s",
                                displayKind: ChatMessage.steerDisplayKind)
        XCTAssertNil(ChatMarkerMessageClassifier.classify(steer))
        // The same opening in a reply is the agent quoting, not a system turn.
        XCTAssertNil(ChatMarkerMessageClassifier.classify(
            makeMessage(role: "assistant", content: "[Continuing toward your standing goal] is what the loop writes.")))
    }

    func testANoteCollapsesToTheHostsShortLine() {
        let text = "[IMPORTANT: Background process proc_1 completed normally (exit code 0).\nCommand: ios-ci-wait 38\nOutput: ...]"
        XCTAssertEqual(JarvisAutomationNote.summary(text: text, displayText: "Background Process Finished: ios-ci-wait 38"),
                       "Background Process Finished: ios-ci-wait 38")
        XCTAssertEqual(JarvisAutomationNote.summary(text: "[Continuing toward your standing goal]\nGoal: ship", displayText: nil),
                       "Continuing toward your standing goal")
    }

    // MARK: - Helpers

    private func makeMessage(role: String?, content: String?) -> ChatMessage {
        ChatMessage(role: role, content: content, timestamp: nil, messageId: "test-id")
    }
}
