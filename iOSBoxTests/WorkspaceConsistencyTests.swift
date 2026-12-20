import AVFAudio
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class WorkspaceConsistencyTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func archive(_ chat: Conversation) -> BackupArchive {
        BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "test",
                      providers: [], presets: [], conversations: [BackupService.snapshot(chat)])
    }

    func testRelationshipScanFollowsSameCountEditsAndRevokedMembership() async throws {
        let db = try database(), context = db.mainContext
        let book = UUID()
        context.insert(BookVolume(id: book, title: "Book", chapterManifest: []))
        let note = ReadingAnnotation(.init(id: UUID(), volumeID: book, bookTitle: "Book", chapterTitle: "A",
            chapterIndex: 0, utf16Offset: 0, excerpt: "example", note: "", updatedAt: .now))
        context.insert(note)
        var project = ChatProject(name: "Allowed", bookIDs: [book])
        let chats = [Conversation(title: "Old"), Conversation(title: "New")]
        for chat in chats {
            context.insert(chat)
            let message = ChatMessage(role: .user, content: "Why?")
            context.insert(message)
            message.conversation = chat
            message.assistanceMetadata.quotedExcerpt = "example"
            message.assistanceMetadata.quoteOrigin = .book(note.snapshot.citation)
            XCTAssertEqual(message.mayReferenceBook, true)
            if chat.title == "Old" { message.mayReferenceBook = nil } // unindexed V17 row
            chat.assistanceSettings.stageSummaries = [.init(sourceIDs: [message.id], notes: .init(conclusions: chat.title))]
        }
        chats[0].assistanceSettings.project = project
        try context.save()
        let initial = try await SourceRelationshipScan.load(container: db, projectID: project.id, bookID: book)
        XCTAssertEqual(initial.links.map(\.chatTitle), ["Old"])
        XCTAssertEqual(initial.notes.first?.matchingLinks.count, 1)
        chats[0].assistanceSettings.project = nil
        chats[1].assistanceSettings.project = project
        note.utf16Offset = 20
        try context.save()
        let changed = try await SourceRelationshipScan.load(container: db, projectID: project.id, bookID: book)
        XCTAssertEqual(changed.links.map(\.chatTitle), ["New"])
        XCTAssertTrue(changed.links.first?.summary?.contains("New") == true)
        XCTAssertEqual(changed.notes.first?.matchingLinks.count, 0)
        project.bookIDs = []
        chats[1].assistanceSettings.project = project
        try context.save()
        let revoked = try await SourceRelationshipScan.load(container: db, projectID: project.id, bookID: book)
        XCTAssertTrue(revoked.availableBooks.isEmpty && revoked.links.isEmpty && revoked.notes.isEmpty)
    }

    func testIndexedCitationOverlapsMatchReferenceIncludingLongSpansAndDuplicateSources() {
        let volume = UUID()
        func citation(_ offset: Int, _ length: Int, chapter: Int = 0) -> ReadingCitation {
            ReadingCitation(KnowledgePassage(id: 1, volumeID: volume, documentTitle: "Book", sectionTitle: "Chapter",
                                             excerpt: String(repeating: "a", count: length), chapterIndex: chapter, utf16Offset: offset))
        }
        let rows = [[citation(0, 1000)], [citation(5, 10), citation(5, 10)], [citation(50, 6)], [citation(40, 2, chapter: 1)]]
        let index = ReadingCitationIndex(rows)
        for offset in 0...1100 {
            let sample = citation(offset, 5)
            XCTAssertEqual(index.matches(sample), rows.indices.filter { i in rows[i].contains { VersionLink.overlaps(sample, $0) } })
        }
    }

    func testImportRefreshesPreviewAndCountsWithoutInsertingMessages() throws {
        let db = try database()
        let context = db.mainContext
        let chat = Conversation()
        context.insert(chat)
        let q = ChatMessage(role: .user, content: "question", sortIndex: 0)
        let a = ChatMessage(role: .assistant, content: "answer", sortIndex: 1)
        for message in [q, a] {
            context.insert(message)
            message.conversation = chat
        }
        chat.recomputeSummary()
        try context.save()
        XCTAssertEqual(chat.messageCount, 2)
        XCTAssertEqual(chat.bookmarkedCount, 0)
        let ledger = SyncTombstoneStore(fileURL: nil)
        var marked = archive(chat)
        var metadata = AssistanceMetadata()
        metadata.isBookmarked = true
        metadata.bookmarkUpdatedTimestamp = 100
        marked.conversations[0].messages[1].assistanceMetadata = metadata
        _ = try BackupService.apply(.full(marked), to: context, tombstonePolicy: .enforce(ledger))
        XCTAssertTrue(a.isBookmarked)
        XCTAssertEqual(chat.bookmarkedCount, 1)
        let answerID = a.id
        var deleted = archive(chat)
        deleted.conversations[0].messages.removeLast()
        deleted.conversations[0].messageChanges = [answerID: .init(time: 200, deleted: true)]
        _ = try BackupService.apply(.full(deleted), to: context, tombstonePolicy: .enforce(ledger))
        XCTAssertEqual(chat.messages.map(\.id), [q.id])
        XCTAssertEqual(chat.messageCount, 1)
        XCTAssertEqual(chat.bookmarkedCount, 0)
        XCTAssertEqual(chat.lastMessagePreview, "question")
        let reopened = ModelContext(db)
        let saved = try XCTUnwrap(reopened.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(saved.lastMessagePreview, "question")
        XCTAssertEqual(saved.messageCount, 1)
    }

    func testCyclicHistoryRejectedBeforeImportAndValidBranchStillRestores() throws {
        let db = try database()
        let chat = Conversation()
        let a = ChatMessage(role: .user, content: "a")
        let b = ChatMessage(role: .assistant, content: "b")
        chat.messages = [a, b]
        chat.activeLeafMessageID = b.id
        a.parentMessageID = b.id
        b.parentMessageID = a.id
        XCTAssertThrowsError(try BackupService.apply(.full(archive(chat)), to: db.mainContext))
        XCTAssertEqual(try db.mainContext.fetchCount(FetchDescriptor<Conversation>()), 0)
        a.parentMessageID = ConversationTree.virtualRootID
        _ = try BackupService.apply(.full(archive(chat)), to: db.mainContext)
        let saved = try XCTUnwrap(db.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(ConversationTree.activeMessages(in: saved).map(\.id), [a.id, b.id])
    }

    func testSharedAncestorsAndLongChainsDoNotRequireRecursion() throws {
        let ids = (0..<BackupArchiveValidator.maximumImportedMessagesPerConversation).map { _ in UUID() }
        var parents = Dictionary(uniqueKeysWithValues: zip(ids.dropFirst(), ids))
        parents[UUID()] = ids[1]
        try BackupImportCoordinator.validateParents(parents)
        parents[ids[0]] = ids.last
        XCTAssertThrowsError(try BackupImportCoordinator.validateParents(parents))
        XCTAssertThrowsError(try BackupImportCoordinator.validateParents([ids[0]: ids[0]]))
    }

    func testRemovedSourcesDoNotReviveSupersededStageInEitherMergeOrder() {
        let old = ConversationStage(editedAt: 1, sourceIDs: [UUID()], notes: .init(conclusions: "old"))
        let newer = ConversationStage(id: old.id, editedAt: 2, sourceIDs: [UUID()], notes: .init(conclusions: "new"))
        let changes = [newer.sourceIDs[0]: MessagePresenceChange(time: 3, deleted: true)]
        XCTAssertNil(ConversationStage.merged([old], [newer], changes: changes))
        XCTAssertNil(ConversationStage.merged([newer], [old], changes: changes))
    }

    func testSearchSnapshotTracksSameIDChangesAndNonterminalEdits() async throws {
        let first = ChatMessage(role: .assistant, content: "original")
        let last = ChatMessage(role: .user, content: "tail")
        let snapshot = MessageSearchText.Snapshot()
        func rows() -> [MessageSearchText] { snapshot.read([first, last]) }
        let initial = rows()
        XCTAssertEqual(rows(), initial)
        first.content = "updated"
        let edited = rows()
        XCTAssertNotEqual(edited, initial)
        first.assistanceMetadata.isBookmarked = true
        let marked = rows()
        XCTAssertNotEqual(marked, edited)
        first.reasoningContent = "answer"
        XCTAssertNotEqual(rows(), marked)
        let hits = try await MessageSearchText.matches(in: rows(), query: "updated answer", bookmarksOnly: true)
        XCTAssertEqual(hits.map(\.id), [first.id])
        XCTAssertEqual(hits.first?.index, 0)
        XCTAssertEqual(snapshot.read([last, first]).map(\.id), [last.id, first.id])
        let replacement = ChatMessage(id: first.id, role: .assistant, content: "replacement")
        let replaced = snapshot.read([replacement, last])
        XCTAssertNotEqual(replaced, rows())
        first.attachments = [MessageAttachment(kind: .document, fileName: "guide.txt", mimeType: "text/plain", byteSize: 1)]
        let fileHits = try await MessageSearchText.matches(in: rows(), query: "guide", bookmarksOnly: false)
        XCTAssertEqual(fileHits.map(\.id), [first.id])
    }
}

extension WorkspaceConsistencyTests {
    func testOfflinePeersConvergeAfterEqualTimestampsAndReplay() throws {
        let a = try database(), b = try database()
        let chat = Conversation(title: "start")
        let message = ChatMessage(role: .user, content: "sample")
        a.mainContext.insert(chat)
        a.mainContext.insert(message)
        message.conversation = chat
        try a.mainContext.save()
        func merge(_ data: BackupArchive, into peer: ModelContainer) throws {
            let payload = try BackupService.decode(BackupService.encode(data))
            _ = try BackupService.apply(payload, to: peer.mainContext, tombstonePolicy: .enforce(SyncTombstoneStore(fileURL: nil)))
        }
        try merge(archive(chat), into: b)
        let other = try XCTUnwrap(b.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        let timestamp = Date.now.timeIntervalSince1970 + 3600
        for (index, peer) in [chat, other].enumerated() {
            peer.title = index == 0 ? "A" : "B"
            peer.folderTag = index == 0 ? "work" : nil
            peer.isPinned = index == 0
            peer.backupState.organizationEdits = .init(title: timestamp, pin: timestamp, tag: timestamp)
            let msg = try XCTUnwrap(peer.messages.first)
            msg.assistanceMetadata.isBookmarked = index == 0
            msg.assistanceMetadata.bookmarkUpdatedTimestamp = timestamp
            try peer.modelContext?.save()
        }
        let left = archive(chat), right = archive(other)
        for _ in 0..<2 {
            try merge(right, into: a)
            try merge(left, into: b)
            XCTAssertEqual(chat.title, other.title)
            XCTAssertEqual(chat.folderTag, other.folderTag)
            XCTAssertEqual(chat.isPinned, other.isPinned)
            XCTAssertFalse(message.isBookmarked)
            XCTAssertEqual(message.isBookmarked, other.messages.first?.isBookmarked)
        }
        chat.rename(to: "after")
        XCTAssertGreaterThan(try XCTUnwrap(chat.backupState.organizationEdits?.title), timestamp)
        try merge(archive(chat), into: b)
        try merge(right, into: b)
        XCTAssertEqual(other.title, "after")
    }

    func testStreamingCompletionSavesCorrectionAfterCheckpointAndDoesNotRepublishIdleFrames() {
        var saved: [String] = []
        let slot = StreamingSlotState(messageID: UUID(), conversationID: UUID(), checkpointHandler: { text, _, _ in saved.append(text) })
        slot.appendContent("draft")
        slot.flushFrame(forceCheckpoint: true)
        let frames = slot.framePublishCount
        slot.flushFrame()
        XCTAssertEqual(slot.framePublishCount, frames)
        slot.complete(finalContent: "final")
        XCTAssertEqual(saved, ["draft", "final"])
    }
}

extension WorkspaceConsistencyTests {
    func testScopedQueriesExcludeOtherChatsAndOrphanBookmarks() throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = ModelConfiguration(url: directory.appendingPathComponent("test.store"), cloudKitDatabase: .none)
        let db = try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self), configurations: config)
        let context = db.mainContext
        let chats = [Conversation(), Conversation(), Conversation()]
        let books = [UUID(), UUID(), UUID()]
        let target = ProviderConfig(name: "provider", protocolType: .openAIResponses, baseURL: "https://example.com")
            .makeTarget(for: ModelSpec(id: "fixture"))
        for (i, chat) in chats.enumerated() {
            context.insert(chat)
            let message = ChatMessage(role: .assistant, content: "\(i)")
            context.insert(message)
            message.conversation = chat
            message.isBookmarked = true
            context.insert(RequestRecord(target: target, spec: nil, conversationID: chat.id, messageID: message.id, kind: .answer))
            context.insert(BookVolume(id: books[i], title: "book", chapterManifest: []))
            context.insert(ReadingAnnotation(.init(id: UUID(), volumeID: books[i], bookTitle: "book", chapterTitle: "chapter",
                chapterIndex: 0, utf16Offset: 0, excerpt: "line", note: "", updatedAt: .now)))
        }
        let orphan = ChatMessage(role: .assistant, content: "orphan")
        orphan.isBookmarked = true
        context.insert(orphan)
        try context.save()
        for count in 0...2 {
            let scope = ProjectScope(chatIDs: chats.prefix(count).map(\.id), bookIDs: Array(books.prefix(count)))
            let messages = try context.fetch(FetchDescriptor(predicate: scope.bookmarks))
            XCTAssertEqual(Set(messages.map(\.content)), Set((0..<count).map(String.init)))
            XCTAssertEqual(try context.fetchCount(FetchDescriptor(predicate: scope.notes)), count)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor(predicate: scope.requests)), count)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor(predicate: scope.books)), count)
        }
    }
}

extension WorkspaceConsistencyTests {
    func testStreamingTailInLongConversationRemainsSearchable() async throws {
        let messages = (0..<4096).map { ChatMessage(role: .assistant, content: "Line \($0)") }
        let cache = MessageSearchText.Snapshot()
        var previous = cache.read(messages)
        var times: [UInt64] = []
        for frame in 0..<12 {
            messages[4095].content += " token \(frame)"
            let start = DispatchTime.now().uptimeNanoseconds
            let current = cache.read(messages)
            times.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertNotEqual(previous.last, current.last)
            XCTAssertEqual(current.last, MessageSearchText(messages[4095]))
            previous = current
        }
        print("StreamTail 4096 median_ms=\(Double(times.sorted()[6]) / 1e6)")
        messages[17].content = "edited"
        messages[1000].isBookmarked = true
        XCTAssertEqual(cache.read(messages), messages.map(MessageSearchText.init))
        XCTAssertEqual(cache.read(Array(messages.dropLast())), messages.dropLast().map(MessageSearchText.init))
        let hits = try await MessageSearchText.matches(in: cache.read(messages), query: "token 11", bookmarksOnly: false)
        XCTAssertEqual(hits.map(\.index), [4095])
    }
}

extension WorkspaceConsistencyTests {
    func testEngineRendersPCMAndDiscardsPendingAudioWithoutRestart() throws {
        let io = VoiceProcessingAudioIO(immediatePlayback: true)
        let engine = AVAudioEngine()
        let node = try VoiceAudioPipeline.makePlaybackSource(io)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        try engine.start()
        defer { engine.stop() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        func render(_ expected: Float) throws {
            XCTAssertEqual(try engine.renderOffline(256, to: buffer), .success)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            XCTAssertTrue((0..<256).allSatisfy { abs(samples[$0] - expected) < 0.001 })
        }
        XCTAssertEqual(io.enqueue([Int16](repeating: 16384, count: 2048).withUnsafeBytes { Data($0) }), 2048)
        try render(0.5)
        XCTAssertGreaterThan(io.renderedFrames, 0)
        io.discardPlayback()
        try render(0)
        XCTAssertEqual(io.renderedFrames, 0)
        XCTAssertEqual(io.enqueue([Int16](repeating: -8192, count: 256).withUnsafeBytes { Data($0) }), 256)
        try render(-0.25)
        XCTAssertEqual(io.renderedFrames, 256)
    }

    func testCorruptExtensionFieldsDoNotWipeSettingsBackupStateOrMetadata() throws {
        let deletedMessageID = UUID()
        let stageID = UUID()
        let sourceID = UUID()
        let project = ChatProject(name: "Keep Project", notes: "Important")
        let chat = Conversation(title: "Resilient")
        var settings = AssistanceSettings(usePersonalMemory: true)
        settings.project = project
        settings.stageSummaries = [ConversationStage(id: stageID, editedAt: 10, sourceIDs: [sourceID], notes: .init(conclusions: "Valid"))]
        chat.assistanceSettings = settings
        chat.backupState.messageChanges = [deletedMessageID: .init(time: 42, deleted: true)]

        let rawData = try XCTUnwrap(chat.assistanceSettingsData)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        json["studyCheckpoint"] = ["goal": "Keep Goal", "status": "future_unknown_status", "editedAt": 5]
        var stages = (json["stageSummaries"] as? [Any]) ?? []
        stages.append(["bad": true])
        json["stageSummaries"] = stages
        let mutatedData = try JSONSerialization.data(withJSONObject: json)
        chat.assistanceSettingsData = mutatedData

        XCTAssertTrue(chat.assistanceSettings.usePersonalMemory)
        XCTAssertEqual(chat.assistanceSettings.project?.name, "Keep Project")
        XCTAssertEqual(chat.assistanceSettings.stageSummaries?.map(\.id), [stageID])
        XCTAssertEqual(chat.assistanceSettings.studyCheckpoint?.goal, "Keep Goal")
        XCTAssertEqual(chat.assistanceSettings.studyCheckpoint?.activity, .active)
        XCTAssertEqual(chat.backupState.messageChanges?[deletedMessageID]?.deleted, true)

        // Encoding failure (non-finite Double) must never wipe existing blob data to nil.
        var badSettings = chat.assistanceSettings
        badSettings.stageSummaries = [ConversationStage(editedAt: .nan, sourceIDs: [sourceID], notes: .init(conclusions: "NaN"))]
        chat.assistanceSettings = badSettings
        XCTAssertNotNil(chat.assistanceSettingsData)
        XCTAssertEqual(chat.backupState.messageChanges?[deletedMessageID]?.deleted, true)

        let msg = ChatMessage(role: .assistant, content: "Bookmarked")
        msg.assistanceMetadata.isBookmarked = true
        let msgData = try XCTUnwrap(msg.assistanceMetadataData)
        var msgJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: msgData) as? [String: Any])
        msgJSON["historySelection"] = ["future_mode": ["unexpected": 1]]
        msg.assistanceMetadataData = try JSONSerialization.data(withJSONObject: msgJSON)
        XCTAssertTrue(msg.assistanceMetadata.isBookmarked)
        XCTAssertNil(msg.assistanceMetadata.historySelection)

        var badMeta = msg.assistanceMetadata
        badMeta.bookmarkUpdatedTimestamp = .nan
        msg.assistanceMetadata = badMeta
        XCTAssertNotNil(msg.assistanceMetadataData)
        XCTAssertTrue(msg.assistanceMetadata.isBookmarked)
    }

    func testManualHistorySelectionAppliesBeforeHistoryTextBudget() {
        let prefs = AppPreferences.shared
        let priorBudget = prefs.historyTextBudget
        prefs.historyTextBudget = 400
        defer { prefs.historyTextBudget = priorBudget }

        let selected = ChatMessage(role: .user, content: "Keep this early turn")
        let huge = ChatMessage(role: .assistant, content: String(repeating: "unselected filler text ", count: 400))
        let current = ChatMessage(role: .user, content: "Current question")
        current.assistanceMetadata.historySelection = .selected([selected.id])

        let prompt = PromptAssembler.buildPromptHistory(messages: [selected, huge, current], limit: 20)
        XCTAssertEqual(prompt.map(\.content), ["Keep this early turn", "Current question"])
    }

    func testCASMaintenanceIgnoresUnrelatedCorruptMetadataFieldAndStillSweepsOrphans() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cas-resilient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let config = ModelConfiguration(url: dir.appendingPathComponent("store.sqlite"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self), configurations: config)
        let cas = CASBlobStore(rootDirectory: dir.appendingPathComponent("CAS", isDirectory: true))
        let drafts = dir.appendingPathComponent("Drafts", isDirectory: true)
        let keptDigest = try cas.storeData(Data("kept-attachment".utf8))
        let orphanDigest = try cas.storeData(Data("orphan-blob".utf8))

        let chat = Conversation(title: "CAS")
        let msg = ChatMessage(role: .user, content: "hi", attachments: [
            MessageAttachment(kind: .document, fileName: "a.txt", mimeType: "text/plain", byteSize: 15, blobDigest: keptDigest)
        ])
        msg.assistanceMetadataData = Data(#"{"historySelection":{"future":123},"revisions":[]}"#.utf8)
        msg.conversation = chat
        container.mainContext.insert(chat)
        container.mainContext.insert(msg)
        try container.mainContext.save()

        let report = await CASMaintenanceCoordinator.sweepOrphans(in: container, draftDirectory: drafts, casStore: cas, gracePeriod: -1)
        XCTAssertEqual(report.deletedCount, 1)
        XCTAssertTrue(cas.contains(digest: keptDigest))
        XCTAssertFalse(cas.contains(digest: orphanDigest))
    }

    func testBackupValidatorBoundsAssistanceSettingsCollectionsAndBytes() throws {
        let oversizedBooks = (0..<13).map { _ in UUID().uuidString }
        let payload: [String: Any] = [
            "formatVersion": BackupArchive.currentFormatVersion,
            "exportedAt": "2026-12-15T00:00:00Z",
            "appVersion": "1.0",
            "providers": [],
            "presets": [],
            "conversations": [[
                "id": UUID().uuidString,
                "title": "Over",
                "messages": [],
                "assistanceSettings": [
                    "project": [
                        "id": UUID().uuidString,
                        "name": "P",
                        "bookIDs": oversizedBooks
                    ]
                ]
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let decoder = BackupArchiveValidator.makeDecoder()
        decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.plain
        XCTAssertThrowsError(try decoder.decode(BackupJSONImportShape.self, from: data)) { error in
            guard case BackupError.fileTooLarge = error else { return XCTFail("Unexpected: \(error)") }
        }

        let chat = Conversation(title: "Budget")
        chat.assistanceSettings.project = ChatProject(name: "P", notes: String(repeating: "a", count: 500))
        var budget = BackupContentBudget(remaining: 200)
        XCTAssertThrowsError(try budget.count(BackupService.snapshot(chat))) { error in
            guard case BackupError.fileTooLarge = error else { return XCTFail("Unexpected: \(error)") }
        }
    }

    func testDefaultTitleRecognizesAllSupportedLocalesAndDraftDateThrottlesTyping() throws {
        for title in ["新对话", "新對話", "New Chat", "新しいチャット"] {
            XCTAssertTrue(Conversation.isDefaultTitle(title), title)
        }
        XCTAssertFalse(Conversation.isDefaultTitle("Custom Topic"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("draft-throttle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatDraftStore(directory: dir)
        let first = UUID(), second = UUID()
        try store.save(ChatDraft(text: "a"), for: first)
        let initialDate = try XCTUnwrap(store.draftDates[first])
        try store.save(ChatDraft(text: "ab"), for: first)
        XCTAssertEqual(store.draftDates[first], initialDate)

        try store.save(ChatDraft(text: "other"), for: second)
        try store.save(ChatDraft(text: "abc"), for: first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(store.draftDates[first]), try XCTUnwrap(store.draftDates[second]))
        try store.save(ChatDraft(text: ""), for: first)
        XCTAssertNil(store.draftDates[first])
    }

    func testWebDAVSyncChannelPendingFlagReflectsWorkspaceChangeIDAndClearsOnReset() {
        let suiteName = "webdav-dirty-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = AppPreferences(defaults: defaults)
        let channel = WebDAVSyncChannel(defaults: defaults)
        XCTAssertFalse(channel.hasLocalChangesPending)
        prefs.webDAVWorkspaceChangeID = UUID().uuidString
        XCTAssertTrue(channel.hasLocalChangesPending)
        channel.clearCachedState(preferences: prefs)
        XCTAssertFalse(channel.hasLocalChangesPending)
        XCTAssertTrue(prefs.webDAVWorkspaceChangeID.isEmpty)
    }

    func testHistorySearchFiltersOutGhostConversationsDeletedFromSwiftData() async throws {
        let container = try database()
        let context = container.mainContext
        let live = Conversation(title: "Live GhostCheck")
        let ghost = Conversation(title: "Ghost GhostCheck")
        context.insert(live)
        context.insert(ghost)
        try context.save()

        let index = SearchIndexRuntime(databaseURL: nil)
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.fullSync(into: index, includeConversations: true, includeBooks: false)
        let ghostID = ghost.id
        context.delete(ghost)
        try context.save()

        let search = ConversationHistorySearch(index: index)
        let hits = try await search.results(
            for: HistorySearchQuery(text: "GhostCheck", scope: .conversations),
            in: container
        )
        XCTAssertEqual(hits.map(\.id), [live.id])
        XCTAssertFalse(hits.contains { $0.id == ghostID })
    }

    func testMemoryCollectionStoreMigratesLegacyPresetBindingsAndKeepsSeparateFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mem-coll-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("preset-knowledge-bindings.json")
        let collectionsURL = dir.appendingPathComponent("memory-collections.json")
        let presetID = UUID()
        let volumeID = UUID()
        let collectionID = UUID()
        let memID = UUID()
        let legacyDict: [String: [UUID]] = [
            presetID.uuidString: [volumeID],
            "\(NamedMemoryCollection.legacyPrefix)\(collectionID.uuidString).写作风格": [memID]
        ]
        try JSONEncoder().encode(legacyDict).write(to: legacyURL)

        let store = MemoryCollectionStore(fileURL: collectionsURL, legacyPresetBindingsURL: legacyURL)
        let migrated = try store.collections()
        XCTAssertEqual(migrated, [NamedMemoryCollection(id: collectionID, name: "写作风格", memoryIDs: [memID])])
        XCTAssertTrue(FileManager.default.fileExists(atPath: collectionsURL.path))

        // Legacy preset bindings keep preset volume mapping while legacy collection keys are pruned.
        let cleanedLegacy = try JSONDecoder().decode([String: [UUID]].self, from: Data(contentsOf: legacyURL))
        XCTAssertEqual(cleanedLegacy[presetID.uuidString], [volumeID])
        XCTAssertFalse(cleanedLegacy.keys.contains { $0.hasPrefix(NamedMemoryCollection.legacyPrefix) })

        // Dedicated store supports independent CRUD.
        try store.rename(collectionID, to: "深度写作")
        XCTAssertEqual(try store.collections().map(\.name), ["深度写作"])
        try store.removeMemories([memID])
        XCTAssertEqual(try store.collections().first?.memoryIDs, [])
        try store.delete(collectionID)
        XCTAssertTrue(try store.collections().isEmpty)
    }

    func testAppEnvironmentLazilyResolvesServices() {
        let isolatedCollections = MemoryCollectionStore(fileURL: nil)
        let env = AppEnvironment(memoryCollections: isolatedCollections)
        XCTAssertTrue(env.memoryCollections === isolatedCollections)
        XCTAssertTrue(env.chat === env.chat)
    }
}
