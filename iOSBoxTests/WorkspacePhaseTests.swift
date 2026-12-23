import Combine
import SwiftData
import XCTest
import FugueExtensionShared
import FugueCore
import FuguePersistence
@testable import iOSBox

@MainActor
final class WorkspacePhaseTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testSaveNotificationNeverCarriesForeignContainerAcrossRunLoopTurns() async throws {
        let db = try database()
        let received = expectation(description: "Only the intended workspace was invalidated")
        received.assertForOverFulfill = true
        let observer = NotificationCenter.default.modelSaves(in: db).sink { event in
            XCTAssertTrue(event.affectsModels(["WorkspaceRecord"]))
            XCTAssertFalse(event.affectsModels(["Conversation"]))
            received.fulfill()
        }
        defer { observer.cancel() }
        try autoreleasepool {
            let temporary = try database()
            temporary.mainContext.insert(Conversation(title: "Unrelated"))
            try temporary.mainContext.save()
        }
        let context = ModelContext(db)
        context.insert(WorkspaceRecord(kind: .workflow, data: Data("local".utf8)))
        try context.save()
        await fulfillment(of: [received], timeout: 3)
    }

    func testDraftReopensWithExactUnsavedTextAndCommitsOnce() async throws {
        let db = try database()
        let context = db.mainContext
        let project = UUID()
        let base = WorkDocument(title: "Plan", body: "v1", projectID: project)
        try base.save(replacing: nil, in: context)
        let first = try DocumentDraft.write(title: "Unsaved", body: "partial", seed: base, saved: base,
                                            replacing: nil, in: context)
        let current = try DocumentDraft.write(title: "Proposal", body: "v2\n\n✍️", seed: base, saved: base,
                                              replacing: first, in: context)
        XCTAssertEqual(first.id, current.id)
        XCTAssertThrowsError(try first.remove(in: context))
        XCTAssertThrowsError(try first.resume(in: context))
        XCTAssertThrowsError(try base.save(replacing: base, in: context, clearing: first))
        XCTAssertEqual(try WorkspaceRecord.find(base.id, in: context)?.workDocument, base)
        var archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "", providers: [], presets: [], conversations: [])
        try archive.captureWorkspace(in: context)
        XCTAssertEqual(archive.workspaceDocuments, [base])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(archive), as: UTF8.self).contains("Proposal"))
        let recent = try await RecentDocument.latest(in: db, projectID: project)
        XCTAssertEqual(recent?.id, current.id)
        XCTAssertTrue(try XCTUnwrap(recent).isDraft)
        let other = try await RecentDocument.latest(in: db, projectID: UUID())
        XCTAssertNil(other)
        let reopened = ModelContext(db)
        let session = try XCTUnwrap(recent).open(in: reopened)
        XCTAssertTrue(session.existing)
        XCTAssertEqual(session.recovery, current)
        XCTAssertEqual(session.seed, base)
        var updated = session.seed
        updated.title = current.title
        updated.revise(current.body)
        try updated.save(replacing: base, in: reopened, clearing: current)
        XCTAssertNil(try WorkspaceRecord.find(current.id, in: reopened))
        XCTAssertThrowsError(try recent?.open(in: reopened))
        let final = try XCTUnwrap(WorkspaceRecord.find(base.id, in: reopened)?.workDocument)
        XCTAssertEqual(final.title, "Proposal")
        XCTAssertEqual(final.body, current.body)
        XCTAssertEqual(final.versions, ["v1"])
    }

    func testCompetingSessionsAndDeletedOriginalRecoverWithoutOverwrite() throws {
        let db = try database()
        let context = db.mainContext
        let base = WorkDocument(title: "Plan", body: "stable")
        try base.save(replacing: nil, in: context)
        let first = try DocumentDraft.write(title: "A", body: "alpha", seed: base, saved: base, replacing: nil, in: context)
        let second = try DocumentDraft.write(title: "B", body: "beta", seed: base, saved: base, replacing: nil, in: context)
        var latest = base
        latest.revise(first.body)
        try latest.save(replacing: base, in: context, clearing: first)
        XCTAssertThrowsError(try base.save(replacing: base, in: context, clearing: second))
        let copy = try second.resume(in: context)
        XCTAssertTrue(copy.recoveredCopy)
        XCTAssertFalse(copy.existing)
        XCTAssertNotEqual(copy.seed.id, base.id)
        let newDraft = try DocumentDraft.write(title: "B", body: "beta2", seed: copy.seed, saved: nil, replacing: second, in: context)
        XCTAssertEqual(try newDraft.resume(in: context).seed.id, copy.seed.id)
        let current = try XCTUnwrap(WorkspaceRecord.find(base.id, in: context))
        XCTAssertEqual(current.workDocument, latest)
        let last = try DocumentDraft.write(title: "C", body: "copy", seed: latest, saved: latest, replacing: nil, in: context)
        context.delete(current)
        try context.save()
        XCTAssertTrue(try last.resume(in: context).recoveredCopy)
        try last.remove(in: context)
        XCTAssertEqual(try newDraft.resume(in: context).recovery?.body, "beta2")
    }

    func testVersionDiffCountsChangedLinesAndKeepsBlankLines() async throws {
        let diff = try await DocumentComparison.compareText("标题\n甲\n\n结尾", with: "标题\n乙\n\n结尾\n")
        XCTAssertEqual(diff.modified, 1)
        XCTAssertEqual(diff.added, 1)
        XCTAssertEqual(diff.removed, 0)
        XCTAssertEqual(diff.changes.first?.before?.excerpt, "甲")
        XCTAssertEqual(diff.changes.first?.after?.excerpt, "乙")
        let same = try await DocumentComparison.compareText("同一行", with: "同一行")
        XCTAssertTrue(same.changes.isEmpty)
        let prefix = String(repeating: "思考", count: 700)
        let long = try await DocumentComparison.compareText(prefix + "一", with: prefix + "二")
        XCTAssertTrue(try XCTUnwrap(long.changes.first).shortened)
        XCTAssertTrue(try XCTUnwrap(long.changes.first?.after?.excerpt).hasSuffix("二"))
        do {
            _ = try await DocumentComparison.compareText("a", with: String(repeating: "\n", count: 2_001))
            XCTFail("A large comparison must offer the full text fallback")
        } catch DocumentComparison.Failure.tooLarge {}
    }

    func testSelectedSourcesOutliveKeywordsAndOnlyInvalidItemsAreRemoved() async throws {
        let db = try database()
        let ctx = db.mainContext
        let a = WorkDocument(title: "First", body: "Find-A")
        let b = WorkDocument(title: "Second", body: "Find-B")
        try a.save(replacing: nil, in: ctx)
        try b.save(replacing: nil, in: ctx)
        let first = try await KnowledgeSearchProjection.load(in: db, projectID: nil, keyword: "Find-A", related: [])
        let second = try await KnowledgeSearchProjection.load(in: db, projectID: nil, keyword: "Find-B", related: [])
        let selected = [try XCTUnwrap(second.local.first { $0.id == .document(b.id) }),
                        try XCTUnwrap(first.local.first { $0.id == .document(a.id) })]
        ctx.insert(WorkspaceRecord(kind: .search, data: Data("unrelated".utf8)))
        try ctx.save()
        XCTAssertEqual(try KnowledgeMatch.validSelections(selected, projectID: nil, in: ctx).map(\.id), selected.map(\.id))
        var changed = a
        changed.revise("SameID")
        try changed.save(replacing: a, in: ctx)
        XCTAssertEqual(try KnowledgeMatch.validSelections(selected, projectID: nil, in: ctx).map(\.id), [.document(b.id)])
        ctx.delete(try XCTUnwrap(WorkspaceRecord.find(b.id, in: ctx)))
        try ctx.save()
        XCTAssertTrue(try KnowledgeMatch.validSelections(selected, projectID: nil, in: ctx).isEmpty)
    }

    func testBrowsingSavedItemsWithoutAQueryKeepsTheProjectScopeAndQuoteHeading() async throws {
        let db = try database()
        let context = db.mainContext
        let project = ChatProject(name: "Site notes", notes: "Do not return project notes")
        let member = try XCTUnwrap(project.save(replacing: nil, in: [], context: context, providers: [], books: [], startChat: true))
        let other = Conversation(title: "Outside")
        context.insert(other)
        for (chat, text) in [(member, "First excerpt"), (other, "Unrelated excerpt")] {
            let message = ChatMessage(role: .assistant, content: text)
            context.insert(message)
            message.conversation = chat
            message.assistanceMetadata.isBookmarked = true
        }
        try context.save()
        let scoped = try await KnowledgeSearchProjection.load(in: db, projectID: project.id, keyword: "",
                                                               related: [], browseSaved: true)
        XCTAssertEqual(scoped.local.count, 1)
        let selected = try XCTUnwrap(scoped.local.first)
        XCTAssertEqual(selected.previewText, "First excerpt")
        XCTAssertTrue(selected.item.text.hasPrefix("《"))
        let all = try await KnowledgeSearchProjection.load(in: db, projectID: nil, keyword: "", related: [], browseSaved: true)
        XCTAssertEqual(Set(all.local.map(\.previewText)), ["First excerpt", "Unrelated excerpt"])
        XCTAssertEqual(try KnowledgeMatch.validSelections(all.local, projectID: project.id, in: context).map(\.id),
                       [selected.id])
        let missing = try await KnowledgeSearchProjection.load(in: db, projectID: UUID(), keyword: "", related: [], browseSaved: true)
        XCTAssertTrue(missing.local.isEmpty)
    }

    func testProjectScopeChecksMembershipBookmarkAndSnapshotSeparately() async throws {
        let db = try database()
        let ctx = db.mainContext
        let project = ChatProject(name: "Research", notes: "MARKER project")
        let chat = try XCTUnwrap(project.save(replacing: nil, in: [], context: ctx, providers: [], books: [], startChat: true))
        let message = ChatMessage(role: .assistant, content: "MARKER answer")
        ctx.insert(message)
        message.conversation = chat
        message.assistanceMetadata.isBookmarked = true
        let stage = ConversationStage(sourceIDs: [message.id], notes: .init(conclusions: "MARKER stage"))
        chat.assistanceSettings.stageSummaries = [stage]
        try ctx.save()
        let scope = try await KnowledgeSearchProjection.load(in: db, projectID: project.id, keyword: "MARKER", related: [])
        XCTAssertEqual(scope.local.count, 3)
        func valid() throws -> Set<KnowledgeMatch.Source> {
            Set(try KnowledgeMatch.validSelections(scope.local, projectID: project.id, in: ctx).map(\.id))
        }
        XCTAssertEqual(try valid().count, 3)
        let active = try XCTUnwrap(ChatProject.current(id: project.id, in: ctx))
        var taskOnlyChange = active
        taskOnlyChange.tasks = [ProjectTask(title: "Unrelated")]
        _ = try taskOnlyChange.save(replacing: active, in: [chat], context: ctx, providers: [], books: [], startChat: false)
        XCTAssertEqual(try valid().count, 3)
        message.assistanceMetadata.isBookmarked = false
        try ctx.save()
        XCTAssertEqual(try valid(), [.stage(chat.id, stage.id), .project(project.id)])
        chat.assistanceSettings.project = nil
        try ctx.save()
        XCTAssertEqual(try valid(), [.project(project.id)])
        ctx.delete(try XCTUnwrap(WorkspaceRecord.find(project.id, in: ctx)))
        try ctx.save()
        XCTAssertTrue(try valid().isEmpty)
    }

    func testProjectDraftIsExplicitUnsentAndCannotUseChangedSettings() throws {
        let db = try database()
        let ctx = db.mainContext
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatDraftStore(directory: dir)
        let book = BookVolume(id: UUID(), title: "Local", chapterManifest: [])
        ctx.insert(book)
        let project = ChatProject(name: "P", instruction: "Check evidence", notes: "Not quoted", bookIDs: [book.id, UUID()])
        _ = try project.save(replacing: nil, in: [], context: ctx, providers: [], books: [book], startChat: false)
        let active = try XCTUnwrap(ChatProject.current(id: project.id, in: ctx))
        let chosen = [ChatMaterial(text: "Only selected text", origin: nil)]
        let linked = try SavedLibraryDraft.create(materials: chosen, in: ctx, project: active, store: store)
        let neutral = try SavedLibraryDraft.create(materials: chosen, in: ctx, store: store)
        XCTAssertEqual(linked.assistanceSettings.project, active)
        XCTAssertEqual(linked.assistanceSettings.knowledgeVolumeIDs, [book.id])
        XCTAssertEqual(linked.systemPrompt, project.instruction)
        XCTAssertEqual(linked.folderTag, project.name)
        XCTAssertNil(neutral.assistanceSettings.project)
        XCTAssertTrue(neutral.assistanceSettings.knowledgeVolumeIDs.isEmpty)
        for chat in [linked, neutral] {
            XCTAssertFalse(chat.assistanceSettings.usePersonalMemory)
            XCTAssertTrue(chat.messages.isEmpty)
            let saved = try store.load(chat.id)
            XCTAssertNil(saved.quotedMaterials)
            XCTAssertEqual(saved.quotedText, chosen[0].text)
            XCTAssertEqual(saved.quoteOrigin, chosen[0].origin)
            let draft = store.state(for: chat.id)
            draft.load()
            XCTAssertEqual(draft.materials, chosen)
            XCTAssertFalse(try XCTUnwrap(store.load(chat.id).quotedText).contains(project.notes))
        }
        var paused = active
        paused.paused = true
        _ = try paused.save(replacing: active, in: [linked, neutral], context: ctx, providers: [], books: [book], startChat: false)
        let updated = try XCTUnwrap(ChatProject.current(id: project.id, in: ctx))
        for stale in [active, updated] {
            XCTAssertThrowsError(try SavedLibraryDraft.create(materials: chosen, in: ctx, project: stale, store: store))
        }
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Conversation>()), 2)
    }

    func testProjectReminderResolvesOnlyTheCorrectSourceAndLegacyTask() throws {
        let db = try database()
        let ctx = db.mainContext
        let project = ChatProject(name: "Tasks")
        let source = Conversation(title: "Source")
        let other = Conversation(title: "Other")
        for chat in [source, other] { ctx.insert(chat); chat.assistanceSettings.project = project }
        let message = ChatMessage(role: .assistant, content: "From here")
        ctx.insert(message)
        message.conversation = source
        try ctx.save()
        let task = ProjectTask(title: "Follow up", sourceConversationID: source.id, sourceMessageID: message.id)
        let url = SystemDeepLink.projectTaskURL(project: project.id, task: task.id)
        XCTAssertEqual(SystemDeepLink.parse(url), .projectTask(project: project.id, task: task.id))
        XCTAssertNil(SystemDeepLink.parse(url.appendingPathComponent("extra")))
        XCTAssertNil(SystemDeepLink.parse(url.deletingLastPathComponent()))
        XCTAssertEqual(task.source(in: [other, source], projectID: project.id)?.conversation.id, source.id)
        XCTAssertEqual(task.source(in: [other, source], projectID: project.id)?.messageID, message.id)
        XCTAssertNil(task.source(in: [other], projectID: project.id))
        source.assistanceSettings.project = nil
        XCTAssertNil(task.source(in: [other, source], projectID: project.id))
        let old = try JSONSerialization.data(withJSONObject: ["id": task.id.uuidString, "title": "Old", "completed": false])
        let legacy = try JSONDecoder().decode(ProjectTask.self, from: old)
        XCTAssertNil(legacy.sourceConversationID)
        XCTAssertNil(legacy.sourceMessageID)
        XCTAssertNil(legacy.source(in: [other], projectID: project.id))
    }

    func testProjectTaskWaitsForUnlockAndNeverCompetesWithANewerDestination() {
        let router = SystemEntryRouter()
        let inbox = QuickEntryInbox(notificationCenter: NotificationCenter())
        let project = UUID()
        let task = UUID()
        let chat = UUID()
        let message = UUID()
        let url = SystemDeepLink.projectTaskURL(project: project, task: task)
        router.setLocked(true, inbox: inbox)
        XCTAssertTrue(router.route(url))
        XCTAssertNil(router.projectLocation)
        router.setLocked(false, inbox: inbox)
        XCTAssertEqual(router.projectLocation, ProjectLocation(projectID: project, taskID: task))
        router.routeSpotlight(conversationID: chat, messageID: message)
        XCTAssertNil(router.projectLocation)
        XCTAssertEqual(router.conversationID, chat)
        XCTAssertEqual(router.messageID, message)
        XCTAssertTrue(router.route(url))
        XCTAssertNil(router.conversationID)
        XCTAssertNil(router.messageID)
        XCTAssertEqual(router.projectLocation?.taskID, task)
    }

    func testReviewProgressTracksMissesAndDateChangesWithoutCountingAttempts() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        var exercise = StudyReview(question: "Why?")
        exercise.record(.missed, at: now.addingTimeInterval(-1), calendar: calendar)
        exercise.record(.independent, at: now, calendar: calendar)
        var card = CoachReviewCard(expression: "repeat", quote: "repeat", note: "")
        card.rate(recalled: false, now: now, calendar: calendar)
        var summary = ReviewDaySummary(reviews: [exercise], english: [card, card], now: now, calendar: calendar)
        XCTAssertEqual(summary.completed, 1)
        XCTAssertEqual(summary.remaining, 1)
        card.rate(recalled: true, now: now, calendar: calendar)
        summary = ReviewDaySummary(reviews: [exercise], english: [card], now: now, calendar: calendar)
        XCTAssertEqual(summary.completed, 2)
        XCTAssertEqual(summary.remaining, 0)
        XCTAssertEqual(summary.next, exercise.due)
        summary = ReviewDaySummary(reviews: [exercise], english: [card], now: exercise.due, calendar: calendar)
        XCTAssertEqual(summary.completed, 0)
        XCTAssertEqual(summary.remaining, 2)
        XCTAssertNil(summary.next)
    }
}
