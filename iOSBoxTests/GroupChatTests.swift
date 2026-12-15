import XCTest
import SwiftData
@testable import iOSBox
import FugueCore
import FugueLLM

@MainActor
final class GroupChatTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func makeLocalProvider() -> ProviderConfig {
        ProviderConfig(
            name: "Local Ollama",
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            iconSymbol: "desktopcomputer",
            accentHex: "#3F6EF6",
            isEnabled: true,
            models: [
                ModelSpec(id: "claude-sonnet", displayName: "Claude Sonnet"),
                ModelSpec(id: "deepseek-r1", displayName: "DeepSeek R1"),
                ModelSpec(id: "gemini-pro", displayName: "Gemini Pro")
            ]
        )
    }

    func testGroupSettingsAndMetadataBackupRoundTrip() throws {
        let provider = makeLocalProvider()
        let target = provider.makeTarget(for: provider.models[0])
        let member = GroupMember(name: "阿泽", title: "损友", avatarEmoji: "😼", accentHex: "#D9822B", rolePrompt: "犀利幽默", target: target, temperature: 0.9)

        let settings = AssistanceSettings(
            isGroupMode: true,
            groupMembers: [member],
            groupSpeakingMode: .roundRobin,
            groupSpeechStyle: .naturalShort,
            groupMaxRelayTurns: 4,
            groupSplitShortBubbles: false
        )
        let encodedSettings = try JSONEncoder().encode(settings)
        let decodedSettings = try JSONDecoder().decode(AssistanceSettings.self, from: encodedSettings)
        XCTAssertEqual(decodedSettings, settings)

        var meta = AssistanceMetadata()
        meta.groupMemberID = member.id
        meta.groupMemberName = member.name
        meta.groupMemberTitle = member.title
        meta.groupMemberEmoji = member.avatarEmoji
        meta.groupSpeechIntent = .rebuttal
        meta.groupReplyToSpeaker = "知夏"
        meta.groupReplyToExcerpt = "先照顾好自己的情绪"
        meta.groupReactions = [GroupReaction(memberID: UUID(), memberName: "方远", memberEmoji: "🧭", emoji: "👍")]
        meta.groupAskedHost = true

        let encodedMeta = try JSONEncoder().encode(meta)
        let decodedMeta = try JSONDecoder().decode(AssistanceMetadata.self, from: encodedMeta)
        XCTAssertEqual(decodedMeta.groupSpeakerDisplayTitle, "损友·阿泽")
        XCTAssertEqual(decodedMeta.groupSpeechIntent, .rebuttal)
        XCTAssertEqual(decodedMeta.groupReactions.count, 1)
        XCTAssertTrue(decodedMeta.groupAskedHost)
    }

    func testBackupKeepsFirstStoredGroupMemberAndRejectsConflictingRoster() throws {
        let store = try makeInMemoryContainer()
        let context = store.mainContext
        let provider = makeLocalProvider()
        let member = GroupMember(name: "Reader", rolePrompt: "", target: provider.makeTarget(for: provider.models[0]), isMuted: true)
        var duplicate = member
        duplicate.isMuted = false
        let chat = Conversation(title: "Reading group")
        chat.assistanceSettings = AssistanceSettings(isGroupMode: true, groupMembers: [member, duplicate])
        context.insert(chat)
        try context.save()

        XCTAssertTrue(chat.activeGroupMembers.isEmpty)
        var archive = try BackupService.makeArchive(context: context)
        XCTAssertEqual(archive.conversations[0].assistanceSettings?.groupMembers, [member])
        archive.conversations[0].assistanceSettings?.groupMembers.append(duplicate)
        XCTAssertThrowsError(try BackupService.apply(.full(archive), to: context)) { error in
            guard case BackupError.conflictingIDs = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testGroupExportIncludesQuotesReactionsAndCapsLongShareCard() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let provider = makeLocalProvider()
        let target = provider.makeTarget(for: provider.models[0])

        let conv = Conversation(title: "导出测试群", assistantEmoji: "🚀", primaryTarget: target)
        conv.isGroupMode = true
        context.insert(conv)

        let uMsg = ChatMessage(role: .user, content: "帮我看看架构", sortIndex: 1)
        var uMeta = AssistanceMetadata()
        uMeta.groupReactions = [GroupReaction(memberID: UUID(), memberName: "沈总", memberEmoji: "🧐", emoji: "👍")]
        uMsg.assistanceMetadata = uMeta

        let longBody = String(repeating: "高并发架构细节验证。", count: 200)
        let aMsg = ChatMessage(role: .assistant, content: longBody, target: target, sortIndex: 2)
        var aMeta = AssistanceMetadata()
        aMeta.groupMemberID = UUID()
        aMeta.groupMemberName = "老王"
        aMeta.groupMemberTitle = "架构师"
        aMeta.groupMemberEmoji = "🧑‍💻"
        aMeta.groupReplyToSpeaker = "林晓"
        aMeta.groupReplyToExcerpt = "先上单体快速试错"
        aMeta.groupReactions = [GroupReaction(memberID: UUID(), memberName: "林晓", memberEmoji: "👩‍💼", emoji: "🔥")]
        aMsg.assistanceMetadata = aMeta

        for m in [uMsg, aMsg] {
            m.conversation = conv
            conv.messages.append(m)
            context.insert(m)
        }
        try context.save()

        let md = ConversationExporter.makeMarkdown(for: conv)
        XCTAssertTrue(md.contains("👍 沈总"))
        XCTAssertTrue(md.contains("回复 林晓：先上单体快速试错"))
        XCTAssertTrue(md.contains("🔥 林晓"))

        let image = ConversationExporter.renderShareImage(for: conv)
        XCTAssertNotNil(image)
    }

    func testBackupMergeSyncsNewerGroupSettingsAndReactionsOnExistingConversation() throws {
        let sourceContainer = try makeInMemoryContainer()
        let sourceCtx = sourceContainer.mainContext
        let targetContainer = try makeInMemoryContainer()
        let targetCtx = targetContainer.mainContext

        let provider = makeLocalProvider()
        sourceCtx.insert(provider)
        let modelTarget = provider.makeTarget(for: provider.models[0])

        let conv = Conversation(title: "初始群名", primaryTarget: modelTarget)
        let memberA = GroupMember(name: "林晓", title: "产品", rolePrompt: "P1", target: modelTarget)
        let localObservers = (1...3).map { index in
            GroupMember(name: "观察员 \(index)", rolePrompt: "", target: modelTarget, isMuted: true)
        }
        conv.isGroupMode = true
        conv.groupMembers = [memberA] + localObservers
        sourceCtx.insert(conv)

        let msg = ChatMessage(role: .user, content: "第一句话", sortIndex: 1)
        msg.conversation = conv
        conv.messages.append(msg)
        sourceCtx.insert(msg)
        try sourceCtx.save()

        // First backup import into targetCtx
        let archiveData1 = try BackupService.encode(BackupService.makeArchive(context: sourceCtx))
        _ = try BackupService.apply(BackupService.decode(archiveData1), to: targetCtx)

        // Mutate group title, members, bookmark & reaction in sourceCtx without adding new message IDs
        let memberB = GroupMember(name: "老王", title: "架构", rolePrompt: "P2", target: modelTarget)
        let alternate = makeLocalProvider()
        sourceCtx.insert(alternate)
        let memberC = GroupMember(name: "小林", rolePrompt: "P3", target: alternate.makeTarget(for: alternate.models[0]))
        let extraMember = GroupMember(name: "新成员", rolePrompt: "P4", target: modelTarget)
        conv.title = "升级后的圆桌群"
        conv.groupMembers = [memberA, memberB, memberC, extraMember]
        conv.updatedAt = Date().addingTimeInterval(30)
        var meta = msg.assistanceMetadata
        meta.isBookmarked = true
        meta.groupReactions = [GroupReaction(memberID: memberB.id, memberName: "老王", memberEmoji: "🧑‍💻", emoji: "🤨")]
        msg.assistanceMetadata = meta
        try sourceCtx.save()

        let archiveData2 = try BackupService.encode(BackupService.makeArchive(context: sourceCtx))
        let summary2 = try BackupService.apply(BackupService.decode(archiveData2), to: targetCtx)
        XCTAssertEqual(summary2.restoredConversations, 1)

        let syncedConv = try XCTUnwrap(targetCtx.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(syncedConv.title, "升级后的圆桌群")
        XCTAssertEqual(syncedConv.groupMembers.map(\.id), [memberA.id] + localObservers.map(\.id) + [memberB.id, memberC.id])
        XCTAssertEqual(syncedConv.activeGroupMembers.map(\.id), [memberA.id, memberB.id])
        let syncedMsg = try XCTUnwrap(syncedConv.messages.first)
        XCTAssertTrue(syncedMsg.assistanceMetadata.isBookmarked)
        XCTAssertEqual(syncedMsg.assistanceMetadata.groupReactions.first?.emoji, "🤨")
    }

    func testDraftAutosaveAndGeminiThoughtSignatureReplay() async throws {
        // 1. Debounced ChatDraftState autosave
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DraftAutosave-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = ChatDraftStore(directory: tempDir)
        let convID = UUID()
        let state = store.state(for: convID)
        state.text = "防抖自动保存草稿内容"
        state.scheduleAutosave(delayMilliseconds: 60)
        try? await Task.sleep(for: .milliseconds(150))
        let reloaded = try store.load(convID)
        XCTAssertEqual(reloaded.text, "防抖自动保存草稿内容")

        // 2. Gemini thought block + signature replay on tool call turn
        let call = LLMToolCall(id: "c1", name: "web_search", argumentsJSON: #"{"query":"Swift 6"}"#, thoughtSignature: "sig-call")
        let req = LLMChatRequest(
            providerName: "Gemini",
            protocolType: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "k",
            customHeaders: [],
            modelID: "gemini-2.5-pro",
            supportsReasoning: true,
            systemPrompt: "",
            messages: [
                LLMPromptMessage(role: .user, content: "查一下 Swift 6"),
                LLMPromptMessage(
                    role: .assistant,
                    content: "",
                    reasoningContent: "先查文档",
                    thinkingBlocks: [LLMThinkingBlock(thinking: "先查文档", signature: "sig-thought")],
                    toolCalls: [call]
                ),
                LLMPromptMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "c1", toolName: "web_search")
            ],
            temperature: 0.5,
            topP: 1.0,
            maxOutputTokens: nil,
            enableThinking: true,
            thinkingBudgetTokens: 2048
        )
        let body = GeminiAdapter.buildRequestBody(req)
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        let modelParts = try XCTUnwrap(contents[1]["parts"] as? [[String: Any]])
        XCTAssertEqual(modelParts.first?["thought"] as? Bool, true)
        XCTAssertEqual(modelParts.first?["thoughtSignature"] as? String, "sig-thought")
    }
}
