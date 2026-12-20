import SwiftData
import XCTest
import FugueExtensionShared
@testable import iOSBox

@MainActor
final class WorkspaceFeatureTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testDeletingLegacyMembersPreservesNewestProjectWithoutMessageContent() throws {
        let db = try database()
        let context = db.mainContext
        let project = ChatProject(name: "Legacy", notes: "notes only", modifiedAt: 1)
        var newest = project
        newest.modifiedAt = 2
        newest.notes = "updated"
        let first = Conversation(title: "Deleted")
        let second = Conversation(title: "Deleted later")
        first.assistanceSettings.project = project
        second.assistanceSettings.project = newest
        context.insert(first)
        context.insert(second)
        try context.save()
        try PendingConversationDeletion.delete([second, first], in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Conversation>()), 0)
        let record = try XCTUnwrap(WorkspaceRecord.find(project.id, in: context))
        XCTAssertEqual(record.project, newest)
        XCTAssertFalse(String(decoding: record.data, as: UTF8.self).contains("Deleted"))
    }

    func testDeletingLastChatKeepsLocalProjectAndNewChatDefaults() throws {
        let container = try database()
        let context = container.mainContext
        let project = ChatProject(name: "Workspace", notes: "local note", tasks: [.init(title: "Review")])
        let created = try XCTUnwrap(project.save(replacing: nil, in: [], context: context, providers: [], books: [], startChat: true))
        context.delete(created)
        try context.save()
        let records = try context.fetch(FetchDescriptor<WorkspaceRecord>())
        let group = try XCTUnwrap(ChatProject.groups(in: [], stored: records).first)
        XCTAssertEqual(group.project.notes, project.notes)
        XCTAssertEqual(group.project.tasks, project.tasks)
        let resumed = try XCTUnwrap(group.project.save(replacing: group.project, in: [], context: context, providers: [], books: [], startChat: true))
        XCTAssertFalse(resumed.assistanceSettings.usePersonalMemory)
        XCTAssertFalse(resumed.systemPrompt.contains("local note"))
    }

    func testWorkflowSeparatorsKeepMultilineInstructions() {
        XCTAssertEqual(WorkDocument.steps(in: " --- \nDraft\nKeep --- inside\n---\n\nTrim\n---"), ["Draft\nKeep --- inside", "Trim"])
        XCTAssertEqual(WorkDocument.steps(in: " --- "), [])
    }

    func testDocumentHistoryIsBoundedAndRefusesStaleOrDeletedEdits() throws {
        let db = try database()
        let context = db.mainContext
        let original = WorkDocument(title: "week", body: "0")
        try original.save(replacing: nil, in: context)
        var copy = original
        for i in 1...15 { copy.revise(String(i)) }
        XCTAssertEqual(copy.versions, (5..<15).map(String.init))
        try copy.save(replacing: original, in: context)
        XCTAssertThrowsError(try original.save(replacing: original, in: context))
        let record = try XCTUnwrap(WorkspaceRecord.find(copy.id, in: context))
        context.delete(record)
        try context.save()
        XCTAssertThrowsError(try original.save(replacing: copy, in: context))
    }

    func testWorkspaceRecoveryPreviewAndSelectionAreIndependent() throws {
        let target = try database()
        let project = ChatProject(name: "Independent")
        let doc = WorkDocument(title: "Notes", body: "private", projectID: project.id)
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "", providers: [], presets: [], conversations: [])
        archive.workspaceDocuments = [doc]
        archive.standaloneProjects = [project]
        let plan = try BackupRecoveryPlan(.encrypted(.init(archive: archive, providerSecrets: [], tavilyAPIKey: "")),
                                          in: target.mainContext)
        XCTAssertEqual(plan.groups.count, 2)
        let skipped = BackupRecoveryPlan.filteredArchive(archive, selected: [.books])
        XCTAssertNil(skipped.workspaceDocuments)
        XCTAssertNil(skipped.standaloneProjects)
        for group in plan.groups {
            XCTAssertEqual(plan.counts[group], 1)
            let filtered = BackupRecoveryPlan.filteredArchive(archive, selected: [group])
            XCTAssertNotEqual(filtered.workspaceDocuments == nil, filtered.standaloneProjects == nil)
            let summary = try plan.apply([group], in: target.mainContext, knowledgeStore: PresetKnowledgeStore(fileURL: nil))
            XCTAssertEqual(summary.workspaceItems, 1)
        }
        XCTAssertEqual(try target.mainContext.fetchCount(FetchDescriptor<WorkspaceRecord>()), 2)
    }

    func testWorkspaceBackupKeepsLocalChangesAndRestoresHistoryOnlyOnce() throws {
        let db = try database()
        let context = db.mainContext
        let project = ChatProject(name: "Standalone")
        let doc = WorkDocument(title: "Report", body: "New", versions: ["First"], projectID: project.id)
        try doc.save(replacing: nil, in: context)
        context.insert(WorkspaceRecord(id: project.id, kind: .project, data: try JSONEncoder().encode(project)))
        context.insert(WorkspaceRecord(kind: .search, data: Data("local only".utf8)))
        try context.save()
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "", providers: [], presets: [], conversations: [])
        try archive.captureWorkspace(in: context)
        XCTAssertEqual(archive.workspaceDocuments, [doc])
        XCTAssertEqual(archive.standaloneProjects, [project])
        let target = try database()
        var local = doc
        local.revise("Edited here")
        try local.save(replacing: nil, in: target.mainContext)
        let restored = try JSONDecoder().decode(BackupArchive.self, from: JSONEncoder().encode(archive))
        XCTAssertEqual(try restored.restoreWorkspace(in: target.mainContext), 2)
        try target.mainContext.save()
        XCTAssertEqual(try restored.restoreWorkspace(in: target.mainContext), 0)
        XCTAssertEqual(try target.mainContext.fetchCount(FetchDescriptor<WorkspaceRecord>()), 3)
        let original = try XCTUnwrap(WorkspaceRecord.find(local.id, in: target.mainContext))
        XCTAssertEqual(try JSONDecoder().decode(WorkDocument.self, from: original.data), local)
        archive.workspaceDocuments = [doc, doc]
        XCTAssertThrowsError(try archive.restoreWorkspace(in: target.mainContext))
    }

    func testVersionLinksRejectCyclesAndDuplicateParents() throws {
        let db = try database()
        let context = db.mainContext
        let a = UUID(), b = UUID(), c = UUID()
        try VersionLink.connect(a, b, in: context)
        try VersionLink.connect(b, c, in: context)
        try VersionLink.connect(b, c, in: context)
        XCTAssertThrowsError(try VersionLink.connect(c, a, in: context))
        XCTAssertThrowsError(try VersionLink.connect(a, c, in: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkspaceRecord>()), 2)
    }

    func testNumericAndUnicodeOverlapIsConservative() {
        XCTAssertEqual(EvidenceNumbers.unmatched(in: "2米，32.8万元", source: "2厘米，32.8万元"), ["2米"])
        let volume = UUID()
        func cite(_ offset: Int, _ text: String) -> ReadingCitation {
            ReadingCitation(KnowledgePassage(id: 1, volumeID: volume, documentTitle: "doc", sectionTitle: "part",
                                              excerpt: text, chapterIndex: 1, utf16Offset: offset))
        }
        XCTAssertTrue(VersionLink.overlaps(cite(3, "🌊桥"), cite(5, "桥")))
        XCTAssertFalse(VersionLink.overlaps(cite(3, "🌊桥"), cite(6, "岸")))
        XCTAssertTrue(DocumentComparison.Change(id: 1, before: cite(0, "12米"), after: cite(0, "12厘米")).numericChange)
    }

    func testBookmarkUsesSaveTimeAndOriginalAnswer() throws {
        let db = try database()
        let context = db.mainContext
        let chat = Conversation(title: "Discussion")
        context.insert(chat)
        let msg = ChatMessage(role: .assistant, content: "New", createdAt: Date(timeIntervalSince1970: 10))
        msg.conversation = chat
        context.insert(msg)
        msg.assistanceMetadata.isBookmarked = true
        msg.assistanceMetadata.bookmarkedText = "Earlier"
        msg.assistanceMetadata.bookmarkUpdatedTimestamp = 120
        try context.save()
        let item = try XCTUnwrap(SavedLibraryItem(message: msg))
        XCTAssertEqual(item.date.timeIntervalSince1970, 120)
        XCTAssertEqual(item.text, "Earlier")
        msg.assistanceMetadata.bookmarkUpdatedTimestamp = nil
        XCTAssertEqual(SavedLibraryItem(message: msg)?.date, msg.createdAt)
    }

    func testReviewKeepsPrivateNotesAcrossMergeButOutOfPrompt() throws {
        var entry = StudyCheckpoint(goal: "Recall", nextQuestion: "Where?")
        entry.record(.missed, for: "Where?", answer: "private", explanation: "correction")
        let copy = try JSONDecoder().decode(StudyCheckpoint.self, from: JSONEncoder().encode(entry))
        let merged = StudyCheckpoint.newest(entry, copy)
        XCTAssertEqual(merged?.reviews?.first?.attempts.count, 1)
        XCTAssertEqual(merged?.reviews?.first?.attempts.first?.answer, "private")
        XCTAssertEqual(merged?.reviews?.first?.attempts.first?.explanation, "correction")
        XCTAssertFalse(entry.tutoringPrompt(base: "").contains("private"))
    }

    func testBudgetRoundTripAndUnknownCostWarning() throws {
        let budget = TurnBudget(currency: "CNY", amount: 1)
        XCTAssertTrue(budget.needsConfirmation(estimate: nil))
        XCTAssertTrue(budget.needsConfirmation(estimate: 0.6, spent: 0.5))
        XCTAssertFalse(budget.needsConfirmation(estimate: 0.6, spent: 0.3))
        let scope = try XCTUnwrap(DraftTurnScope(.init(budget: budget)))
        XCTAssertEqual(try JSONDecoder().decode(DraftTurnScope.self, from: JSONEncoder().encode(scope)).options.budget, budget)
        var options = scope.options
        options.finishSend(.sent, draftUnchanged: true)
        XCTAssertNil(options.budget)
    }

    func testCostAnomalyRequiresFiveKnownPositiveSamples() {
        XCTAssertFalse(ModelRecommendation.isUnusual(10, comparedTo: [1, 1, .nan, 0, 1, 1]))
        XCTAssertFalse(ModelRecommendation.isUnusual(3, comparedTo: [1, 1, 1, 2, 100]))
        XCTAssertTrue(ModelRecommendation.isUnusual(3.1, comparedTo: [1, 1, 1, 2, 100]))
    }

    func testSavedSearchKeepsProjectAndFiltersAndAcceptsLegacyQueries() throws {
        let item = SavedKnowledgeQuery(query: "chapter", project: UUID(), scope: 1, days: 30, model: "m",
                                       fileType: ".pdf", broaden: true, collapse: true)
        XCTAssertEqual(SavedKnowledgeQuery.read(try JSONEncoder().encode(item)), item)
        XCTAssertEqual(SavedKnowledgeQuery.read(Data("earlier".utf8)), SavedKnowledgeQuery(query: "earlier"))
        XCTAssertTrue(SavedKnowledgeQuery.matchesFile("one.PDF", filter: " .pdf "))
        XCTAssertFalse(SavedKnowledgeQuery.matchesFile("one.pdf.txt", filter: "pdf"))
        XCTAssertNotEqual(SavedKnowledgeQuery.normalized("1 2"), SavedKnowledgeQuery.normalized("12"))
    }

    func testHomeShortcutOrderExcludesInvalidAndRepeatedActions() {
        XCTAssertEqual(HomeActions.ordered("daily-review,bad,voice-note,daily-review"), [.review, .voiceNote])
    }
}
