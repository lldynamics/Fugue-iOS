import Foundation
import XCTest
@testable import iOSBox

@MainActor
final class ConversationHomeResumeTests: XCTestCase {
    func testResumesLatestNonemptyConversationAfterFilteringLandingAndStudy() {
        let empty = Conversation()
        let study = Conversation(title: "Study")
        study.messageCount = 2
        let oldest = Conversation(title: "Old")
        oldest.messageCount = 1
        oldest.updatedAt = Date(timeIntervalSince1970: 1)
        let latest = Conversation(title: "Latest")
        latest.messageCount = 3
        latest.updatedAt = Date(timeIntervalSince1970: 2)

        let result = ConversationHomeResume.resolve(
            from: [oldest, empty, study, latest], excluding: study.id, draftDates: [:]
        )
        XCTAssertEqual(result.recentConversation?.id, latest.id)
        XCTAssertFalse(result.recentHasDraft)
        XCTAssertEqual(result.draftCount, 0)
        XCTAssertNil(ConversationHomeResume.resolve(from: [empty], excluding: nil, draftDates: [:]).recentConversation)
    }

    func testResumesLatestUnfinishedWritingNotAnUnrelatedDraftOrEmptyChat() {
        let previous = Conversation(title: "Previous draft")
        let resume = Conversation(title: "Resume draft")
        let sent = Conversation(title: "Already sent")
        sent.messageCount = 2
        let unrelated = UUID()
        let dates = [previous.id: Date(timeIntervalSince1970: 1), resume.id: Date(timeIntervalSince1970: 2),
                     unrelated: Date(timeIntervalSince1970: 3)]
        let result = ConversationHomeResume.resolve(from: [previous, sent, resume], excluding: nil, draftDates: dates)
        XCTAssertEqual(result.latestDraft?.id, resume.id)
        XCTAssertEqual(result.orderedDrafts.map(\.id), [resume.id, previous.id])
        XCTAssertEqual(result.standaloneDraft?.id, resume.id)
        XCTAssertEqual(result.recentConversation?.id, sent.id)
        XCTAssertEqual(result.standaloneRecent?.id, sent.id)
        XCTAssertEqual(result.featuredIDs, Set([sent.id, resume.id]))
    }

    func testAllDraftsIncludesStudyWithoutDuplicatingItInRecentChats() {
        let study = Conversation(title: "Study")
        study.assistanceSettings.studyCheckpoint = .init(goal: "Learn", status: .completed)
        study.messageCount = 10
        let second = Conversation(title: "Other goal")
        second.assistanceSettings.studyCheckpoint = .init(goal: "Read")
        second.messageCount = 7
        second.updatedAt = .distantFuture
        let recent = Conversation(title: "Recent")
        recent.messageCount = 1
        let newestDraft = Conversation()
        let result = ConversationHomeResume.resolve(
            from: [study, second, recent, newestDraft], excluding: study.id,
            draftDates: [recent.id: Date(timeIntervalSince1970: 1), newestDraft.id: Date(timeIntervalSince1970: 2),
                         study.id: Date(timeIntervalSince1970: 3)]
        )
        XCTAssertEqual(result.draftCount, 3)
        XCTAssertTrue(result.needsDraftPicker)
        XCTAssertTrue(result.recentHasDraft)
        XCTAssertEqual(result.standaloneDraft?.id, newestDraft.id)
        XCTAssertEqual(result.orderedDrafts.map(\.id), [study.id, newestDraft.id, recent.id])
        let onlyStudy = ConversationHomeResume.resolve(from: [second], excluding: second.id, draftDates: [second.id: .now])
        XCTAssertTrue(onlyStudy.needsDraftPicker)
        XCTAssertNil(onlyStudy.standaloneDraft)
        XCTAssertNil(onlyStudy.recentConversation)
        XCTAssertEqual(onlyStudy.orderedDrafts.first?.id, second.id)
    }

    func testDraftOnLatestConversationIsRepresentedOnce() {
        let chat = Conversation(title: "Latest with draft")
        chat.messageCount = 2
        let result = ConversationHomeResume.resolve(
            from: [chat], excluding: nil, draftDates: [chat.id: Date(timeIntervalSince1970: 3)]
        )
        XCTAssertEqual(result.recentConversation?.id, chat.id)
        XCTAssertTrue(result.recentHasDraft)
        XCTAssertNil(result.standaloneDraft)
        XCTAssertNil(result.standaloneRecent)
        XCTAssertEqual(result.latestDraft?.id, chat.id)
        XCTAssertEqual(result.draftCount, 1)
        XCTAssertEqual(result.featuredIDs, Set([chat.id]))
    }
}
