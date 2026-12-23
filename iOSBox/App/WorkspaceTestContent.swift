#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftData
import UIKit
import FugueCore
import FuguePersistence

/// Content for the explicitly launched UI test scene.
@MainActor
enum WorkspaceTestContent {
    static func mixedMarkdownReply(turn: Int) -> String {
        let rows = (1...12).map { row in
            "| 第\(turn)站 | 测点\(row) | \(turn + row) | \(row * 2) |"
        }.joined(separator: "\n")
        let code = (1...36).map { "let point\($0) = \(turn) + \($0)" }.joined(separator: "\n")
        return """
        第\(turn)轮回复：山路测量记录

        ## 测点明细

        | 站点 | 编号 | 高度 | 距离 |
        | :--- | :---: | ---: | ---: |
        \(rows)

        根据测点数据计算**平均高度**，并用下面的代码复核。

        $$\\bar{h} = \\frac{1}{12}\\sum_{i=1}^{12} h_i = \(turn + 6).5$$

        ```swift
        \(code)
        ```

        第\(turn)轮记录结束。
        """
    }

    // Most UI tests use a fresh store per launch. Relaunch tests share a unique scope across processes.
    static let persistentDirectory: URL? = {
        let process = ProcessInfo.processInfo
        let prefix = "-ui-test-workspace-store="
        let argument = process.arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        guard let value = argument ?? process.environment["UI_TEST_WORKSPACE_STORE_ID"],
              let id = UUID(uuidString: value) else { return nil }
        return URL.applicationSupportDirectory.appendingPathComponent("WorkspaceUITests", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }()

    static func insert(in context: ModelContext) throws {
        if ProcessInfo.processInfo.arguments.contains("-ui-test-meeting-reminders") {
            let chat = Conversation(id: UUID(uuidString: "0BA84AA4-3E51-4461-AFDC-6659A6A62E32")!, title: "会议待办测试")
            context.insert(chat)
            let source = ChatMessage(id: UUID(uuidString: ProcessInfo.processInfo.environment["UI_TEST_MEETING_SOURCE"] ?? "") ?? UUID(),
                                     role: .user, content: "会议原话：小陈下周给客户发报价。", sortIndex: 0)
            let taskTitle = ProcessInfo.processInfo.environment["UI_TEST_MEETING_TASK"] ?? "小陈发报价"
            let minutes = ChatMessage(id: UUID(uuidString: "9EA513E6-C94A-43D7-8F70-0CA2DF9BF67D")!,
                                      role: .assistant, content: "## 待办事项\n- [ ] \(taskTitle) | 2027-03-12\n- [ ] 联系供应商", sortIndex: 1)
            for message in [source, minutes] { context.insert(message); message.conversation = chat }
            for n in 2..<30 {
                let later = ChatMessage(role: .user, content: "其他记录 \(n)", sortIndex: n)
                context.insert(later); later.conversation = chat
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-voice-practice") {
            AppPreferences.shared.moduleEnglishCoachEnabled = true
            CoachRuntime.shared.completeOnboarding(with: EnglishLearnerProfile())
            let line = LiveVoiceLine(role: .user, text: "Yesterday I go to the bookstore.")
            var profile = PracticeProfile()
            profile.scene = "Bookstore practice"
            var lesson = PracticeLesson(profile: profile, providerID: UUID(), reviewModelID: "fixture", targets: [])
            lesson.reviewed = true
            lesson.callSeconds = 75
            lesson.realtimeModelID = "fixture"
            let practice = try LanguagePractice.saveTranscript([line], model: "fixture", lesson: lesson, in: context)
            practice.messages.first?.assistanceMetadata.practiceCard = PracticeCard(messageID: line.id, quote: "Yesterday I go",
                expression: "Yesterday I went", note: "用过去式讲述昨天的行动。")
            let spec = ModelSpec(id: "fixture-voice")
            let account = ProviderConfig(id: lesson.providerID, name: "Practice fixture", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
            let charge = RequestRecord(target: account.makeTarget(for: spec), spec: spec, conversationID: practice.id, messageID: line.id, kind: .practiceVoice)
            charge.promptTokens = 25; charge.completionTokens = 8
            charge.finish(.succeeded, elapsedMs: 500)
            context.insert(charge)
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-learning-journal") &&
            ProcessInfo.processInfo.arguments.contains("-ui-test-sample-lesson") {
            CoachRuntime.shared.completeOnboarding(with: EnglishLearnerProfile())
            CoachRuntime.shared.loadSampleStarterLesson()
            if ProcessInfo.processInfo.arguments.contains("-ui-test-unfinished-lesson"),
               var lesson = CoachRuntime.shared.activeLesson {
                lesson.title = "Bookshop conversation"
                try CoachRuntime.shared.setActiveLesson(lesson)
                CoachRuntime.shared.appendRoleplayExchange(learnerText: "Do you have a book on local history?",
                    grammarCorrection: nil, nativeRecast: nil, blindspotPattern: nil, tutorReply: "Yes, right here.", tutorHintZh: nil)
            }
        } else if ProcessInfo.processInfo.arguments.contains("-ui-test-learning-journal") &&
                    !ProcessInfo.processInfo.arguments.contains("-ui-test-unreadable-journal") {
            let log = EnglishStudyLogEntry(lessonID: UUID(), dateKey: "2026-01-01", lessonTitle: "Archived lesson",
                shadowingCompletedCount: 2, averagePronunciationScore: 80, spokenTurnCount: 1,
                recastPairs: [EnglishRecastPair(learnerSaid: "I follow up on it.", nativeVersion: "I'll follow up on it.", note: "")],
                newChunks: ["follow up on", "keep you posted"], tutorSummary: "Saved journal entry")
            try CoachRuntime.shared.mergeImported(.init(journalEntries: [log]))
        }
        let reviewsMemory = ProcessInfo.processInfo.arguments.contains("-ui-test-review-memory")
        if ProcessInfo.processInfo.arguments.contains("-ui-test-personas") {
            var sample = ModelSpec(id: "sample-a")
            sample.catalogStatus = .manual
            if ProcessInfo.processInfo.arguments.contains("-ui-test-model-details") {
                sample.supportsVision = true
                sample.supportsReasoning = true
                sample.inputPricePerMillion = reviewsMemory ? 1_000 : 0.1
                sample.outputPricePerMillion = 1
                sample.priceCurrency = "USD"
            }
            var sampleB = ModelSpec(id: "sample-b")
            sampleB.catalogStatus = .manual
            let provider = ProviderConfig(name: "本地模型", protocolType: .openAICompatible, baseURL: "http://127.0.0.1:11434/v1",
                                          models: [sample, sampleB])
            context.insert(provider)
            let member = GroupMember(name: "林舟", rolePrompt: "记录自然观察。", target: provider.makeTarget(for: provider.models[1]))
            _ = try PersonaLibrary.save(member, in: context)
            if ProcessInfo.processInfo.arguments.contains("-ui-test-group-cost") {
                let chair = GroupMember(name: "编辑", rolePrompt: "整理问题。", target: provider.makeTarget(for: sample))
                let chat = Conversation(title: "费用确认圆桌")
                chat.assistanceSettings = AssistanceSettings(isGroupMode: true, groupMembers: [chair, member])
                chat.updatedAt = .now.addingTimeInterval(60)
                context.insert(chat)
                let question = ChatMessage(role: .user, content: "讨论记录的整理方式")
                context.insert(question)
                question.conversation = chat
            }
        }
        let draft = Conversation()
        context.insert(draft)
        if reviewsMemory {
            draft.assistanceSettings.usePersonalMemory = true
            let memory = PersonalMemory(content: "走访笔记优先记录原话。")
            context.insert(memory)
            draft.assistanceSettings.scopedMemoryIDs = [memory.id]
        }
        var writingDraft = ChatDraft(text: "帮我把这份走访笔记整理成三个要点。")
        if let name = ProcessInfo.processInfo.environment["UI_TEST_DRAFT_ATTACHMENT_NAME"] {
            let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 240, height: 160)).pdfData { renderer in
                renderer.beginPage()
                NSString(string: "Field notes").draw(at: CGPoint(x: 16, y: 16), withAttributes: nil)
            }
            writingDraft.attachments = [.init(kind: .document, fileName: name, mimeType: "application/pdf",
                                               dataBase64: pdf.base64EncodedString(), byteSize: pdf.count)]
        }
        let recentProjectWithoutDraft = ProcessInfo.processInfo.arguments.contains("-ui-test-recent-project-no-draft")
        if !recentProjectWithoutDraft { try ChatDraftStore.shared.save(writingDraft, for: draft.id) }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-review-day") {
            var plan = StudyCheckpoint(goal: "整理读书笔记")
            plan.record(.missed, for: "如何标注引文出处？", at: Date.now.addingTimeInterval(-2 * 86400))
            plan.record(.independent, for: "什么是摘录？")
            let study = Conversation(title: plan.goal)
            context.insert(study)
            study.assistanceSettings.studyCheckpoint = plan
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-unpriced-usage") {
            let spec = ModelSpec(id: "notes-model")
            let provider = ProviderConfig(name: "本地测试", protocolType: .openAICompatible,
                                          baseURL: "http://127.0.0.1", models: [spec])
            let row = RequestRecord(target: provider.makeTarget(for: spec), spec: nil, conversationID: draft.id,
                                    messageID: UUID(), kind: .answer)
            row.promptTokens = 30
            row.completionTokens = 15
            row.status = .succeeded
            context.insert(row)
            if ProcessInfo.processInfo.arguments.contains("-ui-test-mixed-pricing") {
                var priced = ModelSpec(id: "priced-model")
                priced.inputPricePerMillion = 1
                priced.outputPricePerMillion = 2
                priced.priceCurrency = "USD"
                let paid = RequestRecord(target: provider.makeTarget(for: priced), spec: priced, conversationID: draft.id,
                                         messageID: UUID(), kind: .answer)
                paid.promptTokens = 500_000
                paid.completionTokens = 250_000
                paid.status = .succeeded
                context.insert(paid)
            }
        }

        var creekChapter = "雨停之后，溪水退回石阶下。\n路边的草倒向同一侧，留下昨夜水流的方向。\n小桥尽头，老人重新挂起了晒茶的竹匾。\n\n我沿着青石小路往回走，听见屋檐最后几滴水落进木桶。"
        if ProcessInfo.processInfo.arguments.contains("-ui-test-long-reading-chapter") {
            for index in 1...48 {
                creekChapter += "\n\n沿溪记录 \(index)。石阶上的水印干了，溪里的石头也渐渐露了出来。"
            }
        }
        let book = try BookLibrary.store(PreparedBook(BookManuscript(title: "山路手记", chapters: [
            BookChapter(title: "启程", text: "山路从村口开始。"),
            BookChapter(title: "溪边的旧路", text: creekChapter)
        ])), in: context)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-large-bookshelf") {
            let manifest = book.chapterManifest
            for index in 1...512 {
                let volume = BookVolume(id: UUID(), title: "Shelf fixture \(index)", chapterManifest: manifest)
                context.insert(volume)
                let chat = Conversation(title: volume.title, assistantEmoji: "📚")
                chat.assistanceSettings.knowledgeVolumeIDs = [volume.id]
                context.insert(chat)
                context.insert(ShelfReadingState(bookID: volume.id))
            }
        }
        let reading = Conversation(title: "山路手记", assistantEmoji: "📚")
        reading.assistanceSettings.knowledgeVolumeIDs = [book.id]
        context.insert(reading)
        let question = ChatMessage(role: .user, content: "作者怎样写出雨后的变化？")
        let answer = ChatMessage(role: .assistant, content: "他用倒伏的草写出昨夜的水势，也用重新晒起的茶写出生活的恢复。\n\n[山路手记 · 溪边的旧路]", sortIndex: 1)
        if ProcessInfo.processInfo.arguments.contains("-ui-test-material-practice") {
            answer.content = "I will keep you posted."
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-code-only-citation") {
            answer.content = "引用代码示例：\n\n```text\n[山路手记 · 溪边的旧路]\n```"
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-reading-code-preview") {
            answer.content += "\n\n```html\n<p>溪边的旧路</p>\n```"
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-formula-appearance") {
            question.content = "怎样计算十二个测点的平均高度？"
            answer.content = #"""
            先把各测点高度相加，再除以测点数。

            $$\bar{h} = \frac{1}{12}\sum_{i=1}^{12}h_i = 505.5$$

            展开求和项，可以逐个核对。

            $$\bar{h} = \frac{500 + 501 + 502 + 503 + 504 + 505 + 506 + 507 + 508 + 509 + 510 + 511}{12} = \frac{6066}{12} = 505.5$$

            > 所有测点使用同一单位，平均高度为 505.5 米。
            """#
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-code-appearance") {
            question.content = "怎样用 Swift 统计沿途的降雨量？"
            answer.content = """
            ```swift
            // 记录沿途三个测站的降雨量
            let route = "溪边的旧路"
            let rain = [12.5, 8.0, 6.5]

            func total(_ mm: [Double]) -> Double {
                return mm.reduce(0, +)
            }

            let amount = total(rain)
            print(route, amount, "mm")
            ```
            """
        }
        answer.assistanceMetadata.knowledgeEvidence = KnowledgeEvidence(query: question.content, passages: [
            .init(id: 1, volumeID: book.id, documentTitle: book.title, sectionTitle: "溪边的旧路", excerpt: "路边的草倒向同一侧", chapterIndex: 1)
        ])
        if ProcessInfo.processInfo.arguments.contains("-ui-test-reading-check"),
           let source = answer.assistanceMetadata.knowledgeEvidence?.passages.first {
            answer.assistanceMetadata.claimChecks = [
                ClaimCheckRecord(checkedText: answer.content, model: "Offline fixture", statements: [
                    .init(text: "草向同一方向倒伏", verdict: "原文支持", quote: "草倒向同一侧", citation: ReadingCitation(source)),
                    .init(text: "茶叶的品种", verdict: "材料不足", quote: nil, citation: nil)
                ])
            ]
        }
        for msg in [question, answer] { context.insert(msg); msg.conversation = reading }

        if let projectID = UUID(uuidString: ProcessInfo.processInfo.environment["UI_TEST_PROJECT_ID"] ?? ""),
           let taskID = UUID(uuidString: ProcessInfo.processInfo.environment["UI_TEST_PROJECT_TASK_ID"] ?? "") {
            let todo = ProjectTask(id: taskID, title: "Review 39", due: Date(),
                                   sourceConversationID: reading.id, sourceMessageID: answer.id)
            let project = ChatProject(id: projectID, name: "Field Notes 39", instruction: "Check observations",
                                      notes: "PAPERCLIP42", bookIDs: [book.id], tasks: [todo],
                                      modifiedAt: Date.now.timeIntervalSince1970 + (recentProjectWithoutDraft ? 60 : 0))
            reading.assistanceSettings.project = project
            reading.assistanceSettings.stageSummaries = [.init(
                sourceIDs: [answer.id],
                notes: .init(conclusions: "Confirmed 39", openQuestions: "Question 39", nextSteps: "Next step 39")
            )]
            let another = Conversation(title: "Other Notes 39")
            another.assistanceSettings.project = project
            context.insert(another)
            context.insert(WorkspaceRecord(id: projectID, kind: .project, data: try JSONEncoder().encode(project)))
            let state = try ShelfReadingState.find(book.id, in: context) ?? ShelfReadingState(bookID: book.id)
            if state.modelContext == nil { context.insert(state) }
            state.setPosition(chapter: 1, paragraph: 1)
        }

        if ProcessInfo.processInfo.arguments.contains("-ui-test-saved-library") {
            let saved = ChatMessage(role: .assistant, content: "BRIDGEQA17｜只引用这一条收藏。", sortIndex: 2)
            saved.assistanceMetadata.isBookmarked = true
            context.insert(saved)
            saved.conversation = reading
            if ProcessInfo.processInfo.arguments.contains("-ui-test-saved-attachments") {
                let attachment = ChatMessage(role: .user, content: "", sortIndex: 3)
                attachment.attachments = [.init(kind: .document, fileName: "ATTACHMENTQA17.pdf",
                    mimeType: "application/pdf", byteSize: 100)]
                attachment.assistanceMetadata.isBookmarked = true
                context.insert(attachment)
                attachment.conversation = reading
            }
            context.insert(ReadingAnnotation(.init(id: UUID(), volumeID: book.id, bookTitle: book.title,
                chapterTitle: "雨后", chapterIndex: 0, utf16Offset: 0,
                excerpt: "摘录测试｜原文保留在书架。", note: "核验批注", updatedAt: .now)))
        }

        if ProcessInfo.processInfo.arguments.contains("-ui-test-compact-timeline") {
            for index in 1...80 {
                let message = ChatMessage(role: .system, content: "短记录 \(index)", sortIndex: index + 1)
                context.insert(message)
                message.conversation = reading
            }
        } else if ProcessInfo.processInfo.arguments.contains("-ui-test-long-timeline") {
            let rounds = ProcessInfo.processInfo.arguments.contains("-ui-test-large-timeline") ? 500 : 16
            let mixed = ProcessInfo.processInfo.arguments.contains("-ui-test-mixed-markdown")
            for index in 1...rounds {
                let prompt = ChatMessage(role: .user, content: "第\(index)次现场记录", sortIndex: 2 * index)
                let content = mixed && index % 4 == 3 ? mixedMarkdownReply(turn: index) : "第\(index)轮回复：已记录溪水与石阶的变化。"
                let reply = ChatMessage(role: .assistant, content: content, sortIndex: 2 * index + 1)
                for message in [prompt, reply] { context.insert(message); message.conversation = reading }
            }
        }

        if ProcessInfo.processInfo.arguments.contains("-ui-test-source-layout") {
            let friend = Conversation(title: "旅人私聊")
            friend.assistanceSettings.bookFriend = BookFriend(bookID: book.id, bookTitle: book.title, name: "旅人",
                                                              aliases: [], throughChapter: 0)
            let group = Conversation(title: "读书小组")
            group.isGroupMode = true
            let notes = try BookLibrary.store(PreparedBook(BookManuscript(title: "走访笔记", chapters: [
                BookChapter(title: "村口", text: "访谈从村口开始。")
            ])), in: context)
            group.assistanceSettings.knowledgeVolumeIDs = [book.id, notes.id]
            for chat in [friend, group] {
                context.insert(chat)
                let turn = ChatMessage(role: .user, content: "从哪一章开始？")
                context.insert(turn)
                turn.conversation = chat
            }
        }

        let arena = Conversation(title: "访谈笔记对比", isArenaMode: true)
        context.insert(arena)
        let group = UUID()
        let prompt = ChatMessage(role: .user, content: "怎样让一份访谈笔记更容易复用？")
        context.insert(prompt)
        prompt.conversation = arena
        for (index, text) in ["按问题整理。先把访谈拆成几个问题，每条结论附上一段原话。下次遇到相同问题时，就能直接找到依据。", "按主题整理。把观察归成几个主题，每个主题保留一个具体例子。写摘要时，再从这些例子里提取共性。"].enumerated() {
            let reply = ChatMessage(role: .assistant, content: text, comparisonGroupID: group, sortIndex: index + 1)
            reply.providerName = "本地测试"
            reply.modelDisplayName = index == 0 ? "演示甲" : "演示乙"
            reply.modelID = "fixture-\(index)"
            context.insert(reply)
            reply.conversation = arena
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-audit-incomplete-currency") {
            var legacy = ModelSpec(id: "legacy-pricing")
            legacy.catalogStatus = .manual
            if ProcessInfo.processInfo.arguments.contains("-ui-test-media-capabilities") {
                legacy.reportedMedia = ModelMediaCapabilities(inputs: ["text", "image", "audio"], outputs: ["text", "audio"])
            }
            legacy.inputPricePerMillion = 0.1
            legacy.outputPricePerMillion = 1
            let provider = ProviderConfig(name: "币种缺失测试", protocolType: .openAICompatible,
                                          baseURL: "http://127.0.0.1", models: [legacy])
            context.insert(provider)
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-audit-tiny-cost") {
            var tiny = ModelSpec(id: "tiny-price")
            tiny.inputPricePerMillion = 0.1
            tiny.outputPricePerMillion = 1
            tiny.priceCurrency = "USD"
            let provider = ProviderConfig(name: "本地测试", protocolType: .openAICompatible,
                                          baseURL: "http://127.0.0.1", models: [tiny])
            let record = RequestRecord(target: provider.makeTarget(for: tiny), spec: tiny, conversationID: draft.id,
                                       messageID: UUID(), kind: .answer)
            record.promptTokens = 1
            record.completionTokens = 0
            record.status = .succeeded
            context.insert(record)
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-audit-stale-group-model") {
            let oldModel = ModelSpec(id: "old-model")
            let removedProvider = ProviderConfig(name: "已移除的服务商", protocolType: .openAICompatible,
                                                 baseURL: "http://127.0.0.1", models: [oldModel])
            let staleGroup = Conversation(title: "失效模型测试群")
            staleGroup.isGroupMode = true
            staleGroup.assistanceSettings.groupMembers = [GroupMember(name: "测试成员", rolePrompt: "演示角色", target: removedProvider.makeTarget(for: oldModel))]
            context.insert(staleGroup)
            let message = ChatMessage(role: .user, content: "测试群内讨论")
            context.insert(message)
            message.conversation = staleGroup
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-test-visual-walkthrough") {
            AppPreferences.shared.moduleEnglishCoachEnabled = true
            AppPreferences.shared.moduleBookFriendsEnabled = true
            AppPreferences.shared.moduleGroupChatEnabled = true
            AppPreferences.shared.moduleUsageTabEnabled = true
            CoachRuntime.shared.completeOnboarding(with: EnglishLearnerProfile())
            CoachRuntime.shared.loadSampleStarterLesson()

            // 1. 12-chapter book with companion reading chat so Typography & Searchable Chapter Popover both shine
            let chapterSubtitles = [
                "山川行旅与夜航灯火", "青石渡口与旧年手稿", "竹林听雨与暗河微光", "荒驿风雪与残碑拓片",
                "峡谷晨雾与铁索浮桥", "古镇书肆与樟木书箱", "芦苇水泊与远帆孤影", "松岭晚钟与山居棋局",
                "石窟壁画与矿物丹青", "潮汐河口与灯塔守夜", "长街夜市与旧铜星盘", "平野晴空与入海航道"
            ]
            let chapters = (1...12).map { idx in
                BookChapter(
                    title: "第\(idx)章 · \(chapterSubtitles[idx - 1])",
                    text: """
                    夜色沿着河谷慢慢铺开，远处的渡口只剩下一盏暖黄的风灯。行路的人把背囊靠在青石阶旁，摊开白日里记下的半页手稿。

                    纸面微凉，墨迹在灯下显出清晰的层次。所谓推演，不过是在纷繁的线索之间留出呼吸的空隙，让每一段证据都能回到它原本的出处。

                    风过竹林时，溪水声比白日更近了一些。明日翻过前方的山脊，便能看见整片开阔的平原与入海的航道。
                    """
                )
            }
            let readyLocalProvider = (try? context.fetch(FetchDescriptor<ProviderConfig>()))?.first {
                NetworkLocation.isLocalOrPrivate(baseURL: $0.baseURL)
            }
            let defaultReadyTarget = readyLocalProvider.flatMap { prov in
                prov.enabledModels.first.map { prov.makeTarget(for: $0) }
            }
            let longBook = try BookLibrary.store(PreparedBook(BookManuscript(title: "远山夜航志", chapters: chapters)), in: context)
            let companion = try BookLibrary.companion(for: longBook, newDiscussion: false, target: defaultReadyTarget, in: context)
            let rq = ChatMessage(role: .user, content: "这一章里「风灯」与「手稿」营造了怎样的叙事节奏？", sortIndex: 0)
            let ra = ChatMessage(
                role: .assistant,
                content: "作者先以渡口孤灯收拢视线，再借摊开手稿将外部山川转入内心推演，动静交替十分克制。\n\n### 节奏层次\n- **远景收束**：河谷夜色与渡口风灯定下沉静基调\n- **近景停驻**：青石阶与微凉纸面带来触觉真实感",
                reasoningContent: "先定位第1章首段与次段的意象切换：从河谷、渡口风灯的远景，切入青石阶、手稿纸面的近景，最后以风过竹林和明日山脊收尾。",
                sortIndex: 1
            )
            ra.modelDisplayName = "Claude Sonnet 4.6"
            ra.providerName = "Anthropic"
            ra.promptTokens = 420
            ra.completionTokens = 168
            ra.cachedTokens = 256
            ra.latencyMs = 1850
            ra.thinkingDurationMs = 640
            for m in [rq, ra] { context.insert(m); m.conversation = companion }

            // 2. 4-Model Arena Comparison with reasoning chains
            let fourArena = Conversation(title: "四模型架构推演对比", isArenaMode: true)
            if let readyLocalProvider {
                let arenaModelSpecs: [(String, String)] = [
                    ("arena-m0", "Claude Opus 4.6"),
                    ("arena-m1", "GPT-5.4"),
                    ("arena-m2", "Gemini 3.1 Pro"),
                    ("arena-m3", "DeepSeek R1")
                ]
                var targets: [ResolvedModelTarget] = []
                for pair in arenaModelSpecs {
                    var s = ModelSpec(id: pair.0, displayName: pair.1, supportsVision: true, supportsReasoning: true)
                    s.catalogStatus = .manual
                    readyLocalProvider.models.append(s)
                    targets.append(readyLocalProvider.makeTarget(for: s))
                }
                fourArena.arenaTargets = targets
            }
            context.insert(fourArena)
            let fourGroup = UUID()
            let aq = ChatMessage(role: .user, content: "在本地优先（Local-First）iPad 应用中，如何兼顾全文检索性能与端到端加密同步？", sortIndex: 0)
            context.insert(aq)
            aq.conversation = fourArena
            let arenaSpecs: [(String, String, String, String, String)] = [
                ("Claude Opus 4.6", "Anthropic", "#D97757", "采用 SQLite FTS5 contentless-delete 索引配合 CAS 内容寻址分片。", "**分层存储架构**：\n1. 本地维护 `contentless_delete=1` 的 FTS5 倒排表；\n2. 附件与长章节按 `SHA-256` 去重落盘；\n3. 远端仅增量同步热状态加密包。"),
                ("GPT-5.4", "OpenAI", "#10A37F", "重点隔离本地明文索引生命周期与远端 AEAD 密文块，避免全量重传。", "**增量热冷分包**：\n- 近 30 天活跃会话打入 `hot-state.enc`（几十 KB）；\n- 历史归档与二进制大对象永不重复上传；\n- 配合墓碑机制实现多端无冲突合并。"),
                ("Gemini 3.1 Pro", "Google", "#4285F4", "结合后台并发 Actor 增量建索引与 PBKDF2 + AES-GCM 逐条目独立随机 Nonce。", "**并发与安全边界**：\n- 利用 Swift 6 `Actor` 串行化写入并异步回源切片；\n- 每个压缩条目使用独立 Nonce 与绑定 AAD，杜绝重放篡改。"),
                ("DeepSeek R1", "DeepSeek", "#4D6BFE", "评估峰值内存预算（<25MB），采用流式 ZIP + LZFSE 边压缩边加密。", "**流式低内存管线**：\n- 备份与同步全程流式分块处理，峰值内存低于 `25 MB`；\n- 检索命中后再按偏移量读取原文段落。")
            ]
            for (i, item) in arenaSpecs.enumerated() {
                let msg = ChatMessage(
                    role: .assistant,
                    content: item.4,
                    reasoningContent: item.3,
                    comparisonGroupID: fourGroup,
                    isSelectedInGroup: i == 0,
                    sortIndex: i + 1
                )
                msg.modelDisplayName = item.0
                msg.providerName = item.1
                msg.accentHex = item.2
                msg.modelID = "arena-m\(i)"
                msg.promptTokens = 512
                msg.completionTokens = 196 + i * 24
                msg.latencyMs = 1420 + i * 260
                msg.thinkingDurationMs = 520 + i * 140
                context.insert(msg)
                msg.conversation = fourArena
            }

            // 3. SVG Artifact + Assistant Image conversation for Docked Canvas & Region Image Studio
            let canvasChat = Conversation(title: "系统架构图与插画", assistantEmoji: "🎨", primaryTarget: defaultReadyTarget)
            context.insert(canvasChat)
            let cq = ChatMessage(role: .user, content: "帮我生成一张「夜奔同步引擎」SVG 架构图，并附一张水墨山居示意图。", sortIndex: 0)
            let svgCode = """
            ```svg
            <svg viewBox="0 0 560 300" xmlns="http://www.w3.org/2000/svg">
              <rect width="560" height="300" rx="20" fill="#FAF7F0"/>
              <rect x="28" y="44" width="148" height="212" rx="14" fill="#FEFDFB" stroke="#D8CFC0" stroke-width="1.5"/>
              <text x="102" y="84" text-anchor="middle" font-size="15" font-weight="bold" fill="#2B2620">SwiftData + CAS</text>
              <text x="102" y="114" text-anchor="middle" font-size="12" fill="#6E655B">SHA-256 去重仓</text>
              <text x="102" y="142" text-anchor="middle" font-size="12" fill="#6E655B">FTS5 毫秒检索</text>
              <rect x="206" y="74" width="148" height="152" rx="14" fill="#F3E6E2" stroke="#AD321A" stroke-width="1.5"/>
              <text x="280" y="118" text-anchor="middle" font-size="15" font-weight="bold" fill="#9E2A15">AES-256-GCM</text>
              <text x="280" y="148" text-anchor="middle" font-size="12" fill="#6E453D">PBKDF2 600K</text>
              <text x="280" y="174" text-anchor="middle" font-size="12" fill="#6E453D">LZFSE 流式压缩</text>
              <rect x="384" y="44" width="148" height="212" rx="14" fill="#FEFDFB" stroke="#D8CFC0" stroke-width="1.5"/>
              <text x="458" y="84" text-anchor="middle" font-size="15" font-weight="bold" fill="#2B2620">WebDAV v2</text>
              <text x="458" y="114" text-anchor="middle" font-size="12" fill="#6E655B">hot-state.enc</text>
              <text x="458" y="142" text-anchor="middle" font-size="12" fill="#6E655B">cold-archive.enc</text>
              <path d="M176 150 L206 150 M354 150 L384 150" stroke="#AD321A" stroke-width="2.5" stroke-linecap="round"/>
            </svg>
            ```
            """
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 420))
            let pngData = renderer.pngData { ctx in
                let cg = ctx.cgContext
                UIColor(red: 0.965, green: 0.945, blue: 0.905, alpha: 1.0).setFill()
                cg.fill(CGRect(x: 0, y: 0, width: 640, height: 420))
                UIColor(red: 0.72, green: 0.23, blue: 0.14, alpha: 0.85).setFill()
                cg.fillEllipse(in: CGRect(x: 430, y: 68, width: 92, height: 92))
                UIColor(red: 0.22, green: 0.27, blue: 0.34, alpha: 0.55).setFill()
                let far = UIBezierPath()
                far.move(to: CGPoint(x: 0, y: 310))
                far.addQuadCurve(to: CGPoint(x: 340, y: 270), controlPoint: CGPoint(x: 170, y: 150))
                far.addQuadCurve(to: CGPoint(x: 640, y: 290), controlPoint: CGPoint(x: 490, y: 175))
                far.addLine(to: CGPoint(x: 640, y: 420))
                far.addLine(to: CGPoint(x: 0, y: 420))
                far.close()
                far.fill()
                UIColor(red: 0.13, green: 0.16, blue: 0.21, alpha: 0.88).setFill()
                let near = UIBezierPath()
                near.move(to: CGPoint(x: 0, y: 350))
                near.addQuadCurve(to: CGPoint(x: 420, y: 330), controlPoint: CGPoint(x: 210, y: 215))
                near.addQuadCurve(to: CGPoint(x: 640, y: 360), controlPoint: CGPoint(x: 540, y: 280))
                near.addLine(to: CGPoint(x: 640, y: 420))
                near.addLine(to: CGPoint(x: 0, y: 420))
                near.close()
                near.fill()
            }
            let imgAttachment = MessageAttachment(
                kind: .image,
                fileName: "ink-mountain.png",
                mimeType: "image/png",
                dataBase64: pngData.base64EncodedString(),
                extractedText: nil,
                byteSize: pngData.count
            )
            let ca = ChatMessage(
                role: .assistant,
                content: "已为你绘制同步引擎三段式架构矢量图与水墨意境配图，可点击代码块右上角 **预览** 在右侧画布常驻查看：\n\n" + svgCode,
                attachments: [imgAttachment],
                sortIndex: 1
            )
            ca.modelDisplayName = "Gemini 3.1 Pro"
            ca.providerName = "Google"
            ca.promptTokens = 310
            ca.completionTokens = 245
            ca.latencyMs = 1620
            for m in [cq, ca] { context.insert(m); m.conversation = canvasChat }

            // 4. Rich multi-day & multi-model speed/cost ledger records
            let ledgerProvider = ProviderConfig(name: "OpenRouter", protocolType: .openAICompatible, baseURL: "https://openrouter.ai/api/v1", isEnabled: true)
            context.insert(ledgerProvider)
            let ledgerModels: [(String, String, Double, Double, Int, Int, Int)] = [
                ("claude-sonnet-4-6", "Claude Sonnet 4.6", 3.0, 15.0, 420, 2650, 195),
                ("gpt-5.4-mini", "GPT-5.4 Mini", 0.4, 1.6, 240, 1480, 160),
                ("gemini-3.1-flash", "Gemini 3.1 Flash", 0.15, 0.6, 180, 1120, 185),
                ("deepseek-r1", "DeepSeek R1", 0.55, 2.19, 680, 4100, 150)
            ]
            for dayOffset in 0..<5 {
                for (mIdx, m) in ledgerModels.enumerated() {
                    var spec = ModelSpec(id: m.0, displayName: m.1, supportsVision: true, supportsReasoning: true)
                    spec.inputPricePerMillion = m.2
                    spec.outputPricePerMillion = m.3
                    spec.priceCurrency = "USD"
                    let started = Calendar.current.date(byAdding: .day, value: -dayOffset, to: Date()) ?? Date()
                    let rec = RequestRecord(
                        target: ledgerProvider.makeTarget(for: spec),
                        spec: spec,
                        conversationID: canvasChat.id,
                        messageID: UUID(),
                        kind: .answer,
                        now: started
                    )
                    rec.promptTokens = 1_800 + dayOffset * 420 + mIdx * 310
                    rec.completionTokens = m.6 + dayOffset * 35
                    rec.cachedTokens = mIdx == 0 ? 1_200 : 400
                    rec.firstContentMs = m.4
                    rec.lastOutputMs = m.5
                    rec.durationMs = m.5 + 40
                    rec.outputChunkCount = 16
                    rec.isStreamed = true
                    rec.status = .succeeded
                    rec.endedAt = started.addingTimeInterval(Double(m.5) / 1000.0)
                    context.insert(rec)
                }
            }
        }
        if let allChats = try? context.fetch(FetchDescriptor<Conversation>()) {
            for chat in allChats {
                chat.recomputeSummary()
            }
        }
        try context.save()
    }
}
#endif
