import Foundation
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class StudyProgressTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testGoalsKeepIndependentDraftsAndCanBePausedCompletedArchivedAndResumed() throws {
        let store = try database()
        let context = store.mainContext
        let draftStore = try ChatDraftStore(directory: TestStoreDirectory.make())
        let initial = try StudyCheckpoint(goal: "First", nextQuestion: "How?").start(in: context) { Conversation() }
        let other = try StudyCheckpoint(goal: "Second", nextQuestion: "Why?").start(in: context) { Conversation() }
        XCTAssertNotEqual(initial.id, other.id)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 2)
        try draftStore.save(ChatDraft(text: "My first answer"), for: initial.id)
        try draftStore.save(ChatDraft(text: "My second answer"), for: other.id)
        for state: StudyCheckpoint.Status in [.paused, .completed, .archived, .active] {
            let previous = try XCTUnwrap(other.assistanceSettings.studyCheckpoint)
            var next = previous
            next.status = state
            try next.save(to: other, replacing: previous, in: context)
            let saved = try XCTUnwrap(other.assistanceSettings.studyCheckpoint)
            XCTAssertEqual(saved.activity, state)
            XCTAssertEqual(saved.exercise, "Why?")
            XCTAssertEqual(saved.tutoringPrompt(base: "Prompt").contains("Why?"), state == .active)
            XCTAssertEqual(try StudyCheckpoint.active(in: ModelContext(store))?.id, state == .active ? other.id : initial.id)
        }
        XCTAssertEqual(try draftStore.load(initial.id).text, "My first answer")
        XCTAssertEqual(try draftStore.load(other.id).text, "My second answer")
        XCTAssertEqual(initial.assistanceSettings.studyCheckpoint?.exercise, "How?")
        XCTAssertThrowsError(try StudyCheckpoint(goal: "Existing").start(in: context) { initial })
        XCTAssertEqual(initial.title, "First")
        let beforeRename = try XCTUnwrap(initial.assistanceSettings.studyCheckpoint)
        var renamed = beforeRename
        renamed.goal = "New topic"
        try renamed.save(to: initial, replacing: beforeRename, in: context)
        XCTAssertEqual(initial.title, "New topic")
        initial.rename(to: "My custom title")
        let beforeSecondRename = try XCTUnwrap(initial.assistanceSettings.studyCheckpoint)
        var edited = beforeSecondRename
        edited.goal = "More detail"
        try edited.save(to: initial, replacing: beforeSecondRename, in: context)
        XCTAssertEqual(initial.title, "My custom title")
    }

    func testReviewStagesArePerExerciseAndGradeDoesNotChangeAnUnsentQuestion() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let day = calendar.startOfDay(for: start)
        var entry = StudyCheckpoint(goal: "Recall", nextQuestion: "Current")
        for (index, days) in [1, 3, 7, 14, 30, 30].enumerated() {
            let date = start.addingTimeInterval(TimeInterval(index))
            entry.record(.independent, for: "Old", at: date, calendar: calendar)
            XCTAssertEqual(entry.reviews?.first?.due, calendar.date(byAdding: .day, value: days, to: day))
        }
        entry.record(.withHint, for: "Old", at: start.addingTimeInterval(120), calendar: calendar)
        entry.record(.missed, for: "Current", at: start.addingTimeInterval(180), calendar: calendar)
        let current = try XCTUnwrap(entry.reviews?.first(where: { $0.question == "Current" }))
        let old = try XCTUnwrap(entry.reviews?.first(where: { $0.question == "Old" }))
        XCTAssertEqual(current.count(.missed), 1)
        XCTAssertEqual(old.count(.independent), 6)
        XCTAssertEqual(old.count(.withHint), 1)
        XCTAssertEqual(old.due, current.due)
        XCTAssertEqual(entry.exercise, "Current")
        XCTAssertEqual(entry.dueCount(at: start), 0)
        XCTAssertEqual(entry.dueCount(at: old.due), 2)
        entry.status = .paused
        entry.record(.independent, for: "Old")
        XCTAssertEqual(entry.dueCount(at: .distantFuture), 0)
        XCTAssertEqual(entry.reviews?.first(where: { $0.question == "Old" }), old)
        entry.status = .active
        XCTAssertEqual(entry.dueCount(at: old.due), 2)
    }

    func testOldCheckpointsAndConcurrentRatingsRoundTripWithoutLosingANewerPause() throws {
        let legacyJSON = """
        {"goal":"Learn","stickingPoint":"","nextQuestion":"Example?","revision":"9C84291F-7AF1-4DD1-A463-F73CE6902598","editedAt":1}
        """
        let old = try JSONDecoder().decode(StudyCheckpoint.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(old.activity, .active)
        XCTAssertTrue(old.orderedReviews.isEmpty)
        let store = try database()
        let context = store.mainContext
        let chat = try StudyCheckpoint(goal: "Learn", nextQuestion: old.nextQuestion).start(in: context) { Conversation() }
        let base = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        var remote = base
        remote.record(.missed, for: base.exercise)
        remote.status = .paused
        remote.editedAt += 1
        remote.revision = UUID()
        var local = base
        local.record(.independent, for: base.exercise)
        local.record(.withHint, for: "Different question")
        try local.save(to: chat, replacing: base, in: context)
        let rated = try XCTUnwrap(chat.assistanceSettings.studyCheckpoint)
        XCTAssertEqual(rated.editedAt, base.editedAt)
        var archive = BackupService.snapshot(chat, forExport: true)
        archive.assistanceSettings?.studyCheckpoint = remote
        let payload = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                    providers: [], presets: [], conversations: [archive])
        let encoded = try JSONEncoder().encode(payload)
        for _ in 0..<2 {
            let decoded = try JSONDecoder().decode(BackupArchive.self, from: encoded)
            _ = try BackupService.apply(.full(decoded), to: context)
        }
        let reopened = ModelContext(store)
        let restored = try XCTUnwrap(try reopened.fetch(FetchDescriptor<Conversation>()).first?.assistanceSettings.studyCheckpoint)
        XCTAssertEqual(restored.activity, .paused)
        XCTAssertEqual(restored.reviews?.count, 2)
        let attempts = try XCTUnwrap(restored.reviews?.first { $0.question == base.exercise })
        XCTAssertEqual(attempts.count(.missed), 1)
        XCTAssertEqual(attempts.count(.independent), 1)
        XCTAssertEqual(StudyCheckpoint.newest(remote, rated), restored)
        XCTAssertEqual(StudyCheckpoint.newest(rated, remote), restored)
    }

    func testSelectedTextSeedsEditableLocalExerciseWithoutIncludingPrivateTitleOrOldReviews() throws {
        let excerpt = "The afternoon tide left a line on the rocks."
        let selection = LearningMaterial(text: " \(excerpt) ", sourceTitle: "Private book name")
        XCTAssertEqual(selection.text, excerpt)
        XCTAssertFalse(selection.wasTruncated)
        var entry = LearningMaterial.studyPlan(for: selection.text)
        entry.record(.missed, for: "Earlier private question")
        XCTAssertEqual(entry.material, excerpt)
        XCTAssertFalse(entry.nextQuestion.isEmpty)
        let prompt = entry.tutoringPrompt(base: "")
        XCTAssertTrue(prompt.contains(excerpt))
        XCTAssertFalse(prompt.contains(selection.sourceTitle))
        XCTAssertFalse(prompt.contains("Earlier private question"))
        let store = try database()
        let chat = try entry.start(in: store.mainContext) { Conversation() }
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertEqual(try store.mainContext.fetchCount(FetchDescriptor<RequestRecord>()), 0)
        let long = LearningMaterial(text: String(repeating: "🌊", count: 2_001), sourceTitle: "")
        XCTAssertEqual(long.text.count, 2_000)
        XCTAssertTrue(long.wasTruncated)
        entry.material = "  "
        XCTAssertNil(entry.normalized.material)
    }

    func testEnglishPracticeTargetsOnlySelectedSentenceAndPreservesMicroLessonAndRatings() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("study-coach.json")
        let runtime = CoachRuntime(fileURL: url)
        XCTAssertTrue(runtime.loadSampleStarterLesson())
        let activeID = try XCTUnwrap(runtime.activeLesson?.id)
        let sentence = "I will keep you posted."
        try runtime.practiceEnglishMaterial("Unrelated sentence.")
        try runtime.practiceEnglishMaterial(sentence)
        let card = try XCTUnwrap(runtime.reviewCards.first(where: { $0.expression == sentence }))
        runtime.rateReviewCard(cardID: card.id, recalled: true)
        let scheduled = try XCTUnwrap(runtime.reviewCards.first(where: { $0.id == card.id }))
        let session = try XCTUnwrap(runtime.practiceEnglishMaterial(" \(sentence) ", scene: "Planning the next release"))
        XCTAssertEqual(session.targets.map(\.id), [card.id])
        XCTAssertEqual(session.targets.map(\.expression), [sentence])
        XCTAssertEqual(session.lastMode, .turnBased)
        XCTAssertTrue(session.isResumable)
        XCTAssertEqual(session.learnerTurnCount, 0)
        let reopened = CoachRuntime(fileURL: url)
        XCTAssertEqual(reopened.activeLesson?.id, activeID)
        XCTAssertEqual(reopened.reviewCards.count, 2)
        XCTAssertEqual(reopened.reviewCards.first(where: { $0.id == card.id })?.successes, 1)
        XCTAssertEqual(reopened.reviewCards.first(where: { $0.id == card.id })?.due, scheduled.due)
        XCTAssertEqual(reopened.freeSession(id: session.id)?.targets, session.targets)
        XCTAssertThrowsError(try reopened.practiceEnglishMaterial("  "))
        XCTAssertThrowsError(try reopened.practiceEnglishMaterial(String(repeating: "a", count: 201)))
        XCTAssertThrowsError(try reopened.practiceEnglishMaterial("Another phrase", scene: " "))
        XCTAssertEqual(reopened.reviewCards.count, 2)
    }

    func testEnglishDraftKeepsOnlyTheChosenSentenceAndDoesNotMisattributeEditedWords() throws {
        let store = try database()
        let context = store.mainContext
        let drafts = try ChatDraftStore(directory: TestStoreDirectory.make())
        let origin = QuoteOrigin.message(conversationID: UUID(), messageID: UUID())
        let material = LearningMaterial(text: "I will keep you posted.", sourceTitle: "Private source", origin: origin)
        let original = try material.makeDraft(.explain, editedText: material.text, in: context, store: drafts)
        let explanation = try drafts.load(original.id)
        XCTAssertEqual(explanation.quotedText, material.text)
        XCTAssertEqual(explanation.quoteOrigin, origin)
        XCTAssertFalse(explanation.text.contains(material.sourceTitle))
        XCTAssertFalse(original.assistanceSettings.usePersonalMemory)
        XCTAssertTrue(original.messages.isEmpty)
        let edited = try material.makeDraft(.rephrase, editedText: "Keep me posted.", in: context, store: drafts)
        let rewrite = try drafts.load(edited.id)
        XCTAssertNotEqual(explanation.text, rewrite.text)
        XCTAssertEqual(rewrite.quotedText, "Keep me posted.")
        XCTAssertNil(rewrite.quoteOrigin)
        XCTAssertEqual(try drafts.load(original.id), explanation)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RequestRecord>()), 0)
    }

    func testUnreadableCoachFileCannotBeOverwrittenByMaterialPractice() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("bad.json")
        let original = Data("unfinished".utf8)
        try original.write(to: url)
        let runtime = CoachRuntime(fileURL: url)
        XCTAssertThrowsError(try runtime.practiceEnglishMaterial("One sentence.", scene: "Coffee shop"))
        XCTAssertTrue(runtime.freePracticeSessions.isEmpty)
        XCTAssertTrue(runtime.reviewCards.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testDefaultExerciseUsesLocaleIndependentKeyAndEmptyAttemptsAreNotDue() throws {
        var checkpoint = StudyCheckpoint(goal: "Recursion", stickingPoint: "base case")
        let emptyCard = StudyReview(question: "Unattempted")
        XCTAssertEqual(emptyCard.due, .distantFuture)
        checkpoint.reviews = [emptyCard]
        XCTAssertEqual(checkpoint.dueCount(at: .now), 0)

        var chineseDevice = StudyCheckpoint(goal: "Recursion", stickingPoint: "base case")
        chineseDevice.record(.independent, for: "中文默认题目", key: chineseDevice.exerciseKey, at: Date(timeIntervalSince1970: 1_800_000_000))
        var englishDevice = StudyCheckpoint(goal: "Recursion", stickingPoint: "base case")
        englishDevice.record(.withHint, for: "English default prompt", key: englishDevice.exerciseKey, at: Date(timeIntervalSince1970: 1_800_000_100))

        let merged = StudyReview.merge(chineseDevice.reviews ?? [], englishDevice.reviews ?? [])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.count(.independent), 1)
        XCTAssertEqual(merged.first?.count(.withHint), 1)

        let futureJSON = Data(#"{"goal":"Keep","status":"future_status","editedAt":1}"#.utf8)
        let decoded = try JSONDecoder().decode(StudyCheckpoint.self, from: futureJSON)
        XCTAssertEqual(decoded.goal, "Keep")
        XCTAssertEqual(decoded.activity, .active)
    }
}
