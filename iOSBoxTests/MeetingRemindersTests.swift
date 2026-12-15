import EventKit
import SwiftData
import XCTest
@testable import iOSBox
import FugueExtensionShared

@MainActor
final class MeetingRemindersTests: XCTestCase {
    func testExtractsOnlyPendingActionsAndPreservesMissingDates() throws {
        let markdown = """
        ## 关键讨论
        - 继续讨论成本
        ### 3. **待办行动项与日程**
        - [ ] 小陈提交报价 | 2026-12-15 16:30
        - [ ] 发会议记录
        - [x] 检查旧版
        ## 待确认问题
        - [ ] 是否追加预算？
        """
        let items = MeetingActionItem.parse(markdown)
        XCTAssertEqual(items.map(\.title), ["小陈提交报价", "发会议记录"])
        let due = try XCTUnwrap(items[0].due)
        XCTAssertEqual(MeetingActionItem.calendar.component(.hour, from: due), 16)
        XCTAssertTrue(items[0].includesTime)
        XCTAssertNil(items[1].due)
        XCTAssertTrue(items.allSatisfy { !$0.selected })
        XCTAssertEqual(items.map(\.id), MeetingActionItem.parse(markdown).map(\.id))
    }

    func testOlderTableWithoutAnExplicitDeadlineCannotTurnAStartDateIntoADueDate() throws {
        let table = """
        ## Action Items
        | Task | Owner | Start date | Deadline |
        | --- | --- | --- | --- |
        | Send quote | Lin | 2026-12-10 | 2026-12-28 |
        | Call client | Wu | 2026-12-10 | TBD |
        """
        let items = MeetingActionItem.parse(table)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].title.contains("Lin"))
        XCTAssertEqual(MeetingActionItem.calendar.component(.day, from: try XCTUnwrap(items[0].due)), 28)
        XCTAssertFalse(items[0].includesTime)
        XCTAssertNil(items[1].due)
        XCTAssertNil(MeetingActionItem.parse("- [ ] Send | 2026-02-31").first?.due)
        XCTAssertEqual(Set(MeetingActionItem.parse("- [ ] Send\n- [ ] Send").map(\.id)).count, 2)
    }

    func testSourceFollowsReplyBranchAndDefersExternalLinkUntilUnlock() throws {
        let chat = Conversation(title: "Review")
        let old = ChatMessage(role: .user, content: "First meeting", sortIndex: 0)
        let reply = ChatMessage(role: .assistant, content: "- [ ] Draft", sortIndex: 1)
        let other = ChatMessage(role: .user, content: "Different meeting", sortIndex: 2)
        chat.messages = [old, reply, other]
        for message in chat.messages { message.conversation = chat }
        XCTAssertEqual(MeetingActionItem.source(for: reply)?.id, old.id)
        reply.parentMessageID = old.id
        chat.activeLeafMessageID = other.id
        XCTAssertEqual(MeetingActionItem.source(for: reply)?.id, old.id)
        let url = SystemDeepLink.meetingURL(conversation: chat.id, message: old.id)
        let router = SystemEntryRouter()
        router.setLocked(true)
        XCTAssertTrue(router.route(url))
        XCTAssertNil(router.conversationID)
        router.setLocked(false)
        XCTAssertEqual(router.conversationID, chat.id)
        XCTAssertEqual(router.messageID, old.id)
        XCTAssertNil(SystemDeepLink.parse(try XCTUnwrap(URL(string: "iosbox://meeting/invalid/invalid"))))
    }

    func testCreatesSelectedRemindersInEventKitAndResolvesOriginalMessage() async throws {
        // This test writes to the system database only on an explicitly dedicated simulator.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("NightRun-Meeting-Test-") == true)
        let ek = EKEventStore()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = MeetingReminderStore(defaults: defaults)
        let chat = UUID(), source = UUID()
        let url = SystemDeepLink.meetingURL(conversation: chat, message: source)
        var items = MeetingActionItem.parse("- [ ] Send quote | 2026-12-15\n- [ ] Later\n- [ ] Unselected")
        items[0].selected = true
        items[0].title = "Send revised quote"
        items[0].due = MeetingActionItem.calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 17, minute: 15))
        items[0].includesTime = true
        items[1].selected = true
        try await service.save(items, source: url) { true }
        var inserted: [EKReminder] = []
        defer { for reminder in inserted { try? ek.remove(reminder, commit: true) } }
        for item in items.prefix(2) {
            let id = try XCTUnwrap(defaults.string(forKey: MeetingReminderStore.receiptKey(for: url, item: item)))
            inserted.append(try XCTUnwrap(ek.calendarItem(withIdentifier: id) as? EKReminder))
        }
        XCTAssertEqual(inserted[0].title, "Send revised quote")
        XCTAssertEqual(inserted[0].notes, url.absoluteString)
        XCTAssertEqual(inserted[0].dueDateComponents?.day, 2)
        XCTAssertEqual(inserted[0].dueDateComponents?.minute, 15)
        XCTAssertEqual(inserted[0].alarms?.count, 1)
        XCTAssertNil(inserted[1].dueDateComponents)
        XCTAssertFalse(service.contains(items[2], source: url))
        let router = SystemEntryRouter()
        XCTAssertTrue(router.route(try XCTUnwrap(inserted[0].url)))
        XCTAssertEqual(router.messageID, source)
        XCTAssertEqual(router.conversationID, chat)
        try await service.save(items, source: url) { true }
        XCTAssertEqual(defaults.string(forKey: MeetingReminderStore.receiptKey(for: url, item: items[0])), inserted[0].calendarItemIdentifier)
    }
}
