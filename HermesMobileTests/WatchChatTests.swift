import XCTest
@testable import HermesMobile

/// A chat as the Watch carries it (`WatchChat`) and the wait for JARVIS's answer to what the
/// owner sent from the wrist (`WatchAnswerWait`). Both are pure, so the phone tests the Watch's.
final class WatchChatTests: XCTestCase {

    private let sentAt = Date(timeIntervalSince1970: 1_794_500_000)

    private func said(_ id: String, _ role: WatchChatMessage.Role, _ text: String, after seconds: TimeInterval = 1) -> WatchChatMessage {
        WatchChatMessage(id: id, role: role, text: text, at: sentAt.addingTimeInterval(seconds))
    }

    private func chat(_ messages: [WatchChatMessage], working: Bool? = false) -> WatchChat {
        WatchChat(sessionID: "tip", messages: messages, isWorking: working)
    }

    private func waiting(_ text: String = "ship it", over chat: WatchChat? = nil) -> WatchAnswerWait {
        WatchAnswerWait(sent: text, sessionID: "tip", chat: chat, at: sentAt, readsAloud: true)
    }

    // MARK: What crosses

    func testAChatCarriesItsNewestMessagesAndALongOneSaysItWasCut() {
        let long = String(repeating: "a", count: WatchChatMessage.textLimit + 1)
        let messages = (0..<12).map { said("m\($0)", .owner, "\($0)") } + [said("last", .jarvis, long)]

        let carried = chat(messages).messages
        XCTAssertEqual(carried.count, WatchChat.messageLimit)
        XCTAssertEqual(carried.last?.id, "last", "The newest stay, oldest first")
        XCTAssertEqual(carried.last?.text.count, WatchChatMessage.textLimit)
        XCTAssertEqual(carried.last?.isCut, true)
        XCTAssertEqual(carried.first?.isCut, false)
    }

    func testAChatOfWideCharactersStillFitsOneMessageToTheWatch() throws {
        let long = String(repeating: "👩‍👩‍👧‍👦", count: WatchChatMessage.textLimit)
        let carried = chat((0..<10).map { said("m\($0)", .jarvis, long) })
        XCTAssertEqual(carried.messages.map(\.id), ["m9"], "The older ones give way; the newest is kept")
    }

    func testTheLastLineIsJarvissEvenUnderTheOwnersOwn() {
        XCTAssertEqual(chat([said("1", .jarvis, "Done.\nBuild 121 is up."), said("2", .owner, "thanks")]).lastLine,
                       "Done. Build 121 is up.")
        XCTAssertNil(chat([said("2", .owner, "thanks")]).lastLine)
    }

    // MARK: The wait

    func testTheAnswerIsWhatJarvisSaysAfterTheOwnersMessageOnceTheTurnIsOver() {
        let before = chat([said("1", .jarvis, "Good morning.", after: -900)])
        var wait = waiting(over: before)

        XCTAssertNil(wait.read(before, now: sentAt.addingTimeInterval(1)), "The host has not kept the message yet")
        XCTAssertEqual(wait.unsaved(in: before), "ship it", "So the screen shows it itself")

        let sent = before.messages + [said("2", .owner, "ship it")]
        XCTAssertNil(wait.read(chat(sent, working: true), now: sentAt.addingTimeInterval(4)))
        XCTAssertNil(wait.unsaved(in: chat(sent)))

        let onTheWay = chat(sent + [said("3", .jarvis, "Let me check.")], working: true)
        XCTAssertEqual(wait.read(onTheWay, now: sentAt.addingTimeInterval(8)),
                       WatchAnswerWait.News(message: onTheWay.messages[2], isNew: true, isAnswer: false), "Said on the way: shown, not the answer")
        XCTAssertEqual(wait.phase, .waiting)
        XCTAssertNil(wait.read(onTheWay, now: sentAt.addingTimeInterval(12)), "The same words are not news twice")

        let done = chat(onTheWay.messages + [said("4", .jarvis, "Shipped.")])
        XCTAssertEqual(wait.read(done, now: sentAt.addingTimeInterval(16)),
                       WatchAnswerWait.News(message: done.messages[3], isNew: true, isAnswer: true))
        XCTAssertEqual(wait.phase, .answered)
        XCTAssertNil(wait.read(done, now: sentAt.addingTimeInterval(20)), "Read aloud once")
    }

    func testAnEarlierMessageWithTheSameWordsIsNotTakenForThisOne() {
        let earlier = chat([said("1", .owner, "Yes", after: -30), said("2", .jarvis, "Deleted the old build.", after: -20)])
        var known = waiting("Yes", over: earlier)
        XCTAssertNil(known.read(earlier, now: sentAt.addingTimeInterval(4)), "The chat held it before the send")

        let yesterday = chat([said("1", .owner, "Yes", after: -86_400), said("2", .jarvis, "Good night.", after: -86_000)])
        var unread = waiting("Yes")
        XCTAssertNil(unread.read(yesterday, now: sentAt.addingTimeInterval(4)), "Nor one from long before, on a chat never read")
        XCTAssertEqual(unread.phase, .waiting)
    }

    func testAHostThatCannotSayWhetherItIsWorkingLeavesTheFirstReplyAsTheAnswer() {
        var wait = waiting()
        let news = wait.read(chat([said("1", .owner, "ship it"), said("2", .jarvis, "Shipped.")], working: nil), now: sentAt)
        XCTAssertEqual(news?.isAnswer, true)
    }

    func testTheWaitGivesUpAfterAWhileAndStillTakesAnAnswerThatComesLater() {
        var wait = waiting()
        wait.missed(now: sentAt.addingTimeInterval(WatchAnswerWait.patience - 1))
        XCTAssertEqual(wait.phase, .waiting)
        wait.missed(now: sentAt.addingTimeInterval(WatchAnswerWait.patience))
        XCTAssertEqual(wait.phase, .gaveUp)

        let late = chat([said("1", .owner, "ship it"), said("2", .jarvis, "Shipped.", after: 200)])
        XCTAssertEqual(wait.read(late, now: sentAt.addingTimeInterval(210))?.isAnswer, true)
        XCTAssertEqual(wait.phase, .answered)
    }

    func testAnotherChatsReadingIsNotThisOnes() {
        var wait = waiting()
        let other = WatchChat(sessionID: "other", messages: [said("1", .owner, "ship it"), said("2", .jarvis, "Shipped.")])
        XCTAssertNil(wait.read(other, now: sentAt))
        XCTAssertEqual(wait.phase, .waiting)
    }
}
