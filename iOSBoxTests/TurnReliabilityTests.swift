import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class TurnReliabilityTests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func archive(_ chats: [Conversation]) -> BackupArchive {
        BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "test",
                      providers: [], presets: [], conversations: chats.map { BackupService.snapshot($0) })
    }

    func testProjectMergeDoesNotBlockNextConfigurationOrReplaceLocalEdits() throws {
        let db = try database()
        let ctx = db.mainContext
        let a = Conversation(systemPrompt: "one")
        let b = Conversation(systemPrompt: "independent")
        let latest = ChatProject(name: "P", notes: "latest", modifiedAt: 5)
        var old = latest
        old.modifiedAt = 1
        old.notes = "old"
        a.assistanceSettings.project = latest
        b.assistanceSettings.project = old
        var incoming = archive([a, b])
        _ = try BackupService.apply(.full(incoming), to: ctx)
        let chats = try ctx.fetch(FetchDescriptor<Conversation>())
        let local = try XCTUnwrap(chats.first { $0.id == a.id })
        let peer = try XCTUnwrap(chats.first { $0.id == b.id })
        XCTAssertEqual(peer.assistanceSettings.project, latest)
        XCTAssertEqual(peer.systemPrompt, "independent")
        incoming.conversations.removeLast()
        incoming.conversations[0].assistanceSettings?.project = old
        incoming.exportedAt.addTimeInterval(10)
        _ = try BackupService.apply(.full(incoming), to: ctx)
        XCTAssertEqual(local.assistanceSettings.project, latest)
        incoming.exportedAt.addTimeInterval(10)
        incoming.conversations[0].systemPrompt = "two"
        _ = try BackupService.apply(.full(incoming), to: ctx)
        XCTAssertEqual(local.systemPrompt, "two")
        local.systemPrompt = "local change"
        try ctx.save()
        incoming.exportedAt.addTimeInterval(10)
        incoming.conversations[0].systemPrompt = "three"
        var newer = latest
        newer.modifiedAt = 8
        newer.notes = "shared"
        incoming.conversations[0].assistanceSettings?.project = newer
        _ = try BackupService.apply(.full(incoming), to: ctx)
        XCTAssertEqual(local.systemPrompt, "local change")
        XCTAssertEqual(peer.assistanceSettings.project, newer)
        XCTAssertEqual(peer.systemPrompt, "independent")
    }

    func testConfigurationHashAndHistorySelectionStableAcrossReloads() throws {
        let chat = Conversation()
        let before = try BackupService.snapshot(chat).configurationDigest()
        let ids = Set((0..<12).map { _ in UUID() })
        chat.assistanceSettings.scopedMemoryIDs = ids
        chat.assistanceSettings.project = ChatProject(name: "local")
        let bytes = try JSONEncoder().encode(BackupService.snapshot(chat))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let selection = try encoder.encode(TurnHistorySelection.selected(ids))
        for _ in 0..<5 {
            let decoded = try JSONDecoder().decode(ConversationBackup.self, from: bytes)
            XCTAssertEqual(try decoded.configurationDigest(), before)
            let history = try JSONDecoder().decode(TurnHistorySelection.self, from: selection)
            XCTAssertEqual(try encoder.encode(history), selection)
        }
    }

    func testLongHistorySelectionsRoundTripPlainEncryptedAndSyncPayloads() throws {
        let dir = try TestStoreDirectory.make()
        let chat = Conversation()
        let prior = (0..<1025).map { ChatMessage(role: .assistant, content: "answer", sortIndex: $0) }
        let q = ChatMessage(role: .user, content: "question", sortIndex: prior.count)
        let selection = TurnHistorySelection.selected(Set(prior.map(\.id)))
        q.assistanceMetadata.historySelection = selection
        chat.messages = prior + [q]
        let payload = EncryptedBackupService.FullPayload(archive: archive([chat]), providerSecrets: [], tavilyAPIKey: "")
        func check(_ value: EncryptedBackupService.FullPayload) {
            XCTAssertEqual(value.archive.conversations.first?.messages.last?.assistanceMetadata?.historySelection, selection)
        }
        for password: String? in [nil, "RoundTripTest2026!"] {
            let url = dir.appendingPathComponent(UUID().uuidString)
            try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: password, to: url)
            check(try FugueV2Packager.readStreamingArchiveFile(at: url, password: password))
        }
        let parts = try FugueV2Packager.partitionPayload(payload, isEncrypted: true)
        check(try FugueV2Packager.assembleFullPayload(hotData: parts.hotData, coldData: parts.coldData, manifest: parts.manifest))
    }

    func testForkPreservesSelectedHistoryForBothSidesOfTurn() throws {
        let db = try database()
        let ctx = db.mainContext
        let chat = Conversation()
        let prior = ChatMessage(role: .assistant, content: "kept", sortIndex: 0)
        let other = ChatMessage(role: .user, content: "not selected", sortIndex: 1)
        let question = ChatMessage(role: .user, content: "ask", sortIndex: 2)
        let reply = ChatMessage(role: .assistant, content: "answer", sortIndex: 3)
        for row in [question, reply] { row.assistanceMetadata.historySelection = .selected([prior.id, UUID()]) }
        chat.messages = [prior, other, question, reply]
        ctx.insert(chat)
        try ctx.save()
        let fork = try ConversationMutator().forkConversation(upTo: reply, in: chat, context: ctx)
        let copied = fork.sortedMessages
        let first = try XCTUnwrap(copied.first)
        XCTAssertNotEqual(first.id, prior.id)
        for row in copied.suffix(2) { XCTAssertEqual(row.assistanceMetadata.historySelection, .selected([first.id])) }
        XCTAssertEqual(PromptAssembler.buildPromptHistory(messages: Array(copied.dropLast()), limit: 20).map(\.content), ["kept", "ask"])
    }

    func testMultisourceQuoteAtWhitespaceBoundarySurvivesDraftAndSend() throws {
        let db = try database()
        let ctx = db.mainContext
        let chat = Conversation()
        ctx.insert(chat)
        let dir = try TestStoreDirectory.make()
        let store = ChatDraftStore(directory: dir)
        let draft = store.state(for: chat.id)
        draft.load()
        draft.addReplyQuote(String(repeating: "a", count: 1600), origin: nil)
        draft.addReplyQuote(String(repeating: "b", count: 1599) + " remaining", origin: nil)
        let loaded = try store.load(chat.id)
        let options = ComposerRequestOptions().forSend(in: chat, quote: loaded.quotedText, materials: loaded.quotedMaterials)
        guard case .success(let turn) = ConversationMutator().appendUserTurn(trimmedText: "ask", attachments: [], in: chat,
                                                                              context: ctx, options: options) else { return XCTFail() }
        XCTAssertEqual(turn.userMessage.assistanceMetadata.quotedMaterials?.count, 2)
        let prompt = PromptAssembler.buildPromptHistory(messages: [turn.userMessage], limit: 20)
        XCTAssertTrue(prompt.first?.content.contains("[2] bbbb") == true)
    }

    func testRestartKeepsRestrictionsAndReferencesWithoutSearchActivation() throws {
        let dir = try TestStoreDirectory.make()
        let id = UUID()
        let store = ChatDraftStore(directory: dir)
        let draft = store.state(for: id)
        draft.load()
        draft.text = "ask"
        let ids: Set<UUID> = [UUID(), UUID()]
        draft.requestOptions = .init(historySelection: .selected(ids), useSearch: true, readsProviderPage: true,
                                     searchQuery: "old search", omitMemory: true, omitKnowledge: true)
        try draft.replaceMaterials([.init(text: "one", origin: nil), .init(text: "two", origin: nil)])
        let reopened = ChatDraftStore(directory: dir).state(for: id)
        reopened.load()
        XCTAssertEqual(reopened.materials, draft.materials)
        XCTAssertEqual(reopened.requestOptions, .init(historySelection: .selected(ids), omitMemory: true, omitKnowledge: true))
        let recovery = reopened.knowledgeFailureRecovery()
        reopened.requestOptions = .init(omitMemory: true)
        reopened.text = ""
        reopened.quotedText = nil
        recovery()
        XCTAssertTrue(reopened.text.isEmpty)
    }

    func testLegacyDigestUpgradeAndIndependentLocalPreferences() throws {
        let db = try database()
        let ctx = db.mainContext
        let chat = Conversation(systemPrompt: "initial")
        ctx.insert(chat)
        var incoming = archive([chat])
        let baseline = try BackupService.snapshot(chat).configurationDigest(legacy: true)
        chat.backupState.lastImportedSettings = .init(digest: baseline, exportedAt: .distantPast)
        try ctx.save()
        incoming.conversations[0].systemPrompt = "upgraded"
        _ = try BackupService.apply(.full(incoming), to: ctx)
        XCTAssertEqual(chat.systemPrompt, "upgraded")
        XCTAssertEqual(chat.backupState.lastImportedSettings?.portableDigest, true)
        chat.assistanceSettings.scopedMemoryIDs = [UUID()]
        chat.contextMessageLimit = 6
        try ctx.save()
        incoming.exportedAt.addTimeInterval(4)
        incoming.conversations[0].systemPrompt = "new"
        _ = try BackupService.apply(.full(incoming), to: ctx)
        XCTAssertEqual(chat.systemPrompt, "new")
        XCTAssertEqual(chat.contextMessageLimit, 6)
        XCTAssertEqual(chat.assistanceSettings.scopedMemoryIDs?.count, 1)
    }

    func testLongTablePreviewRetainsEveryRowAndValidCharacters() throws {
        let rows = ["|col1|col2|", "|---|---|"] + (1...180).map { "|\($0)|" + String(repeating: "数据", count: 24) + "|" }
        let source = rows.joined(separator: "\n")
        let blocks = MarkdownBlockParser.parseCached(source)
        guard case .tablePreview(let full, let preview) = blocks.first else { return XCTFail("Expected preview") }
        XCTAssertEqual(full.joined(separator: "\n"), source)
        XCTAssertLessThanOrEqual(preview.utf8.count, 16_000)
        XCTAssertFalse(preview.contains("�"))
        XCTAssertFalse(preview.contains("|180|"))
        XCTAssertTrue(full.last?.contains("|180|") == true)
        XCTAssertEqual(MarkdownBlockParser.parseStreaming(source), blocks)
    }

    func testPreviewBudgetTracksActualDraftAndSwitchingBack() {
        let prefs = AppPreferences.shared
        let old = prefs.historyTextBudget
        defer { prefs.historyTextBudget = old }
        prefs.historyTextBudget = 2048
        let chat = Conversation()
        let longText = String(repeating: "文", count: 1000)
        chat.messages = [ChatMessage(role: .user, content: longText)]
        func estimate(_ body: String) -> Int {
            TokenEstimator.estimateUpcomingInput(conversation: chat, providers: [], draftText: body, attachments: [],
                                                 quotedText: nil, target: nil).history
        }
        let short = estimate("x")
        XCTAssertGreaterThan(short, 1000)
        XCTAssertLessThan(estimate(longText), 10)
        XCTAssertEqual(estimate("x"), short)
    }
}
