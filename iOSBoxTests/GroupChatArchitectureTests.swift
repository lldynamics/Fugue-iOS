import Foundation
import FugueCore
import SwiftData
import Testing
@testable import iOSBox

@Suite("Group Chat Orchestration Layered Architecture", .serialized)
@MainActor
struct GroupChatArchitectureTests {
    private func makeTarget(_ modelID: String = "gpt-5.4") -> ResolvedModelTarget {
        let provider = ProviderConfig(
            name: "Local",
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1",
            models: [ModelSpec(id: modelID)]
        )
        return provider.makeTarget(for: provider.models[0])
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    @Test("PromptLanguageDetector classifies English vs Chinese/mixed user turns while ignoring excluded context")
    func promptLanguageDetectorClassifiesCorrectly() {
        let englishMsg = ChatMessage(role: .user, content: "Compare distributed consensus trade-offs.", sortIndex: 0)
        #expect(PromptLanguageDetector.prefersEnglish(in: [englishMsg]))

        let chineseMsg = ChatMessage(role: .user, content: "对比分布式共识的权衡", sortIndex: 1)
        #expect(!PromptLanguageDetector.prefersEnglish(in: [englishMsg, chineseMsg]))

        let excludedChinese = ChatMessage(role: .user, content: "这段中文被排除", sortIndex: 2)
        var meta = AssistanceMetadata()
        meta.isExcludedFromContext = true
        excludedChinese.assistanceMetadata = meta
        #expect(PromptLanguageDetector.prefersEnglish(in: [englishMsg, excludedChinese]))

        #expect(!PromptLanguageDetector.prefersEnglish(in: []))
    }

    @Test("GroupStreamSanitizer strips self-prefixes, holds back split tail directives, and parses PASS/host questions")
    func streamSanitizerFiltersIncrementalChunks() {
        var sanitizer = GroupStreamSanitizer(speakerName: "老王", speakerDisplayLabel: "架构师·老王")
        var streamed = ""
        for chunk in ["[架构师·老王]: ", "这个方案延迟太高。", " [[GROUP_", "META: next=@陈总 | intent=rebuttal | react=🤔]]"] {
            streamed += sanitizer.ingest(chunk)
        }
        #expect(!streamed.contains("[[GROUP_META"))
        #expect(!streamed.contains("[架构师·老王]"))

        let finalized = sanitizer.finalize()
        #expect(finalized.visibleText == "这个方案延迟太高。")
        #expect(finalized.directive.nextTargetRaw == "@陈总")
        #expect(finalized.directive.suggestedIntent == .rebuttal)
        #expect(finalized.directive.reactionEmoji == "🤔")
        #expect(!finalized.directive.isPass)

        var passSanitizer = GroupStreamSanitizer(speakerName: "小李", speakerDisplayLabel: "小李")
        #expect(passSanitizer.ingest("[PA").isEmpty)
        #expect(passSanitizer.ingest("SS]").isEmpty)
        let passOut = passSanitizer.finalize()
        #expect(passOut.directive.isPass)
        #expect(passOut.visibleText.isEmpty)

        #expect(!GroupStreamSanitizer.detectsHostQuestion(in: "@你们觉得怎么样？"))
        #expect(GroupStreamSanitizer.detectsHostQuestion(in: "预算上限是多少，@你？"))
    }

    @Test("GroupMentionParser resolves explicit picks, broadcasts, and rejects email/partial-word false positives")
    func mentionParserHandlesBoundariesAndBroadcasts() {
        let target = makeTarget()
        let wang = GroupMember(name: "老王", title: "架构师", rolePrompt: "关注系统性能", target: target)
        let chen = GroupMember(name: "陈总", title: "投资人", rolePrompt: "关注商业模式", target: target)
        let members = [wang, chen]

        let single = GroupMentionParser.extractMentions(in: "请问 @老王，你觉得 editor@example.com 怎么样？", activeMembers: members)
        #expect(!single.mentionsAll)
        #expect(single.members.map(\.id) == [wang.id])

        let broadcast = GroupMentionParser.extractMentions(in: "@所有人 亮明立场", activeMembers: members)
        #expect(broadcast.mentionsAll)
        #expect(broadcast.members.count == 2)

        let noFalsePositive = GroupMentionParser.extractMentions(in: "@everyoneElse check https://a.b/@all", activeMembers: members)
        #expect(!noFalsePositive.mentionsAll)
        #expect(noFalsePositive.members.isEmpty)
    }

    @Test("GroupSpeakerScheduler ranks by relevance, rotates round-robin, and prioritizes inline mentions over tail tags")
    func speakerSchedulerPlansAndRoutesRelays() {
        let target = makeTarget()
        let infra = GroupMember(name: "老王", title: "架构师", rolePrompt: "专注数据库索引与缓存延迟优化", target: target)
        let finance = GroupMember(name: "陈总", title: "财务官", rolePrompt: "专注现金流与季度预算核算", target: target)
        let product = GroupMember(name: "林洁", title: "产品经理", rolePrompt: "专注用户体验与留存增长", target: target)
        let members = [infra, finance, product]

        let smartPlan = GroupSpeakerScheduler.selectInitialPlan(
            userText: "怎么把数据库查询缓存延迟降到 5ms 以内？",
            activeMembers: members,
            speakingMode: .smartRelay,
            maxRelayTurns: 3,
            priorMessages: []
        )
        #expect(smartPlan.first?.member.id == infra.id)
        #expect(smartPlan.first?.intent == .openPerspective)

        let prevMsg = ChatMessage(role: .assistant, content: "我先说", sortIndex: 0)
        var prevMeta = AssistanceMetadata()
        prevMeta.groupMemberID = infra.id
        prevMsg.assistanceMetadata = prevMeta
        let rrPlan = GroupSpeakerScheduler.selectInitialPlan(
            userText: "继续",
            activeMembers: members,
            speakingMode: .roundRobin,
            maxRelayTurns: 3,
            priorMessages: [prevMsg]
        )
        #expect(rrPlan.map(\.member.id) == [finance.id, product.id, infra.id])

        // Inline @mention beats tail next directive; HOST stops relay immediately.
        let inlineNext = GroupSpeakerScheduler.selectNextRelaySpeaker(
            after: infra,
            visibleReply: "@林洁 从体验看这能接受吗？",
            directive: GroupTurnDirective(nextTargetRaw: "@陈总", suggestedIntent: .probeDetail),
            activeMembers: members,
            spokenMemberIDs: [infra.id],
            turnsCompleted: 1,
            maxRelayTurns: 3,
            speakingMode: .smartRelay
        )
        #expect(inlineNext?.member.id == product.id)
        #expect(inlineNext?.intent == .probeDetail)

        let stopForHost = GroupSpeakerScheduler.selectNextRelaySpeaker(
            after: infra,
            visibleReply: "等群主确认。",
            directive: GroupTurnDirective(nextTargetRaw: "HOST", asksHost: true),
            activeMembers: members,
            spokenMemberIDs: [infra.id],
            turnsCompleted: 1,
            maxRelayTurns: 3,
            speakingMode: .smartRelay
        )
        #expect(stopForHost == nil)
    }

    @Test("GroupPromptBuilder flips speaker perspective, defuses untrusted source tags, and emits bilingual prompts")
    func promptBuilderFlipsPerspectiveAndDefusesSources() {
        let target = makeTarget()
        let wang = GroupMember(name: "老王", title: "架构师", rolePrompt: "严谨务实", target: target)
        let chen = GroupMember(name: "陈总", title: "投资人", rolePrompt: "看重回报", target: target)

        let u1 = ChatMessage(role: .user, content: "我们要自研向量引擎吗？", sortIndex: 0)
        let mWang = ChatMessage(role: .assistant, content: "没必要从零写。", sortIndex: 1)
        var wangMeta = AssistanceMetadata()
        wangMeta.groupMemberID = wang.id
        wangMeta.groupMemberName = wang.name
        mWang.assistanceMetadata = wangMeta

        let mChen = ChatMessage(role: .assistant, content: "同意，成本太高。", sortIndex: 2)
        var chenMeta = AssistanceMetadata()
        chenMeta.groupMemberID = chen.id
        chenMeta.groupMemberName = chen.name
        mChen.assistanceMetadata = chenMeta

        let historyForWang = GroupPromptBuilder.buildPromptHistory(messages: [u1, mWang, mChen], for: wang, limit: 10)
        #expect(historyForWang.map(\.role) == [.user, .assistant, .user])
        #expect(historyForWang[1].content == "没必要从零写。")
        #expect(historyForWang[2].content.contains("陈总"))

        let zhSystem = GroupPromptBuilder.buildSystemPrompt(
            for: wang,
            activeMembers: [wang, chen],
            speechStyle: .naturalShort,
            intent: .rebuttal,
            baseSystemPrompt: "公共背景",
            allowPass: true,
            preferEnglish: false
        )
        #expect(zhSystem.contains("【挑刺反驳】"))
        #expect(zhSystem.contains("`[PASS]`"))

        let enSystem = GroupPromptBuilder.buildSystemPrompt(
            for: wang,
            activeMembers: [wang, chen],
            speechStyle: .deepDebate,
            intent: .vote,
            baseSystemPrompt: "",
            allowPass: true,
            preferEnglish: true
        )
        #expect(enSystem.contains("[Roundtable Vote]"))
        #expect(!enSystem.contains("`[PASS]`"))
    }

    @Test("GroupReplyPostProcessor and GroupBubbleEmitter attach quotes/reactions and split short conversational bubbles")
    func postProcessorAndBubbleEmitterWorkCleanly() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let target = makeTarget()
        let wang = GroupMember(name: "老王", title: "架构师", rolePrompt: "务实", target: target)
        let chen = GroupMember(name: "陈总", title: "投资人", rolePrompt: "犀利", target: target)
        let lin = GroupMember(name: "林洁", title: "产品经理", rolePrompt: "细腻", target: target)

        let chat = Conversation(title: "圆桌", primaryTarget: target)
        chat.assistanceSettings.isGroupMode = true
        chat.assistanceSettings.groupMembers = [wang, chen, lin]
        chat.assistanceSettings.groupSpeechStyle = .naturalShort
        chat.assistanceSettings.groupSplitShortBubbles = true
        context.insert(chat)

        let firstMsg = ChatMessage(role: .assistant, content: "直接上 SQLite FTS5 就够了。", target: target, sortIndex: 0)
        var firstMeta = AssistanceMetadata()
        firstMeta.groupMemberID = wang.id
        firstMeta.groupMemberName = wang.name
        firstMsg.assistanceMetadata = firstMeta
        firstMsg.conversation = chat
        chat.messages.append(firstMsg)
        context.insert(firstMsg)

        let secondMsg = ChatMessage(role: .assistant, content: "先别急着定结论！\n\n@老王 你算过并发写入锁竞争吗？", target: target, sortIndex: 1)
        var secondMeta = AssistanceMetadata()
        secondMeta.groupMemberID = chen.id
        secondMeta.groupMemberName = chen.name
        secondMsg.assistanceMetadata = secondMeta
        secondMsg.conversation = chat
        chat.messages.append(secondMsg)
        context.insert(secondMsg)
        try context.save()

        let emitter = GroupBubbleEmitter(burstDelay: .zero)
        var roundMessages: [ChatMessage] = [firstMsg]
        let routed = await emitter.finalizeAndEmit(
            replyMsg: secondMsg,
            step: (chen, .rebuttal, false),
            target: target,
            directive: GroupTurnDirective(asksHost: true, reactionEmoji: "🔥"),
            settings: chat.assistanceSettings,
            activeMembers: [wang, chen, lin],
            priorActive: [firstMsg],
            shouldUseTree: false,
            conversation: chat,
            context: context,
            roundMessages: &roundMessages
        )

        #expect(routed == "先别急着定结论！\n\n@老王 你算过并发写入锁竞争吗？")
        #expect(roundMessages.count == 3) // firstMsg + 2 split bubbles from secondMsg
        #expect(secondMsg.content == "先别急着定结论！")
        #expect(secondMsg.assistanceMetadata.groupReplyToMessageID == firstMsg.id)
        #expect(secondMsg.assistanceMetadata.groupAskedHost == false)
        #expect(roundMessages.last?.content == "@老王 你算过并发写入锁竞争吗？")
        #expect(roundMessages.last?.assistanceMetadata.groupAskedHost == true)
        #expect(firstMsg.assistanceMetadata.groupReactions.first?.memberID == wang.id || firstMsg.assistanceMetadata.groupReactions.first?.memberID == lin.id)
        #expect(firstMsg.assistanceMetadata.groupReactions.first?.emoji == "🔥")

        // Code blocks must NEVER be split into multiple bubbles.
        let codeReply = "先看代码：\n\n```swift\nlet x = 1\n```"
        #expect(GroupReplyPostProcessor.splitShortBubbles(codeReply, style: .naturalShort, enabled: true, intent: .openPerspective) == [codeReply])
    }
}
