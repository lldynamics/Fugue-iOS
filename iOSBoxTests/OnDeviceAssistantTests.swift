import Foundation
import SwiftData
import Testing
@testable import iOSBox
import FugueCore
import FugueLLM

private actor ManualMemoryCancelGate {
    private(set) var started = false
    func wait() async throws -> String {
        started = true
        try await Task.sleep(for: .seconds(30))
        return #"{"relationship_summary":"Unexpected","upsert_memories":[],"obsolete_memories":[]}"#
    }
}

@Suite("On-Device FoundationModels Utility Tasks", .serialized)
@MainActor
struct OnDeviceAssistantTests {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func makeProvider(name: String = "LocalMock", modelID: String = "mock-1") -> ProviderConfig {
        ProviderConfig(
            name: name,
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            isEnabled: true,
            models: [ModelSpec(id: modelID, displayName: modelID)]
        )
    }

    @Test("Manual title generation uses only the approved recipient")
    func manualTitleRejectsChangedRecipient() async throws {
        let preferences = AppPreferences.shared
        let previous = (preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID)
        defer { (preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID) = previous }
        preferences.preferOnDeviceUtilityTasks = false
        preferences.defaultUtilityTargetID = nil
        let container = try makeContainer()
        let context = container.mainContext
        let first = makeProvider(name: "First", modelID: "first")
        let second = makeProvider(name: "Second", modelID: "second")
        context.insert(first); context.insert(second)
        let approvedTarget = first.makeTarget(for: first.models[0])
        let chat = Conversation(title: "Untitled", primaryTarget: approvedTarget)
        context.insert(chat)
        let question = ChatMessage(role: .user, content: "A question", sortIndex: 1)
        let answer = ChatMessage(role: .assistant, content: "An answer", sortIndex: 2)
        answer.parentMessageID = question.id
        question.conversation = chat; answer.conversation = chat
        context.insert(question); context.insert(answer)
        chat.messages = [question, answer]; chat.activeLeafMessageID = answer.id
        try context.save()
        let approval = ManualTitleApproval(target: approvedTarget, validate: first.transmissionCheck(for: approvedTarget.modelID))
        let engine = ChatRuntime(stream: { request in
            #expect(request.modelID == approvedTarget.modelID)
            return AsyncThrowingStream { stream in stream.yield(.contentDelta("Approved title")); stream.yield(.done); stream.finish() }
        })
        chat.primaryTarget = second.makeTarget(for: second.models[0])
        #expect(await engine.jobs.generateSmartTitle(for: chat, providers: [first, second], context: context, manualApproval: approval) == nil)
        chat.primaryTarget = approvedTarget
        #expect(await engine.jobs.generateSmartTitle(for: chat, providers: [first, second], context: context, manualApproval: approval) == "Approved title")
    }

    @Test("Manual friend memory requires the approved connection")
    func manualFriendMemoryRejectsChangedConnection() async throws {
        let preferences = AppPreferences.shared
        let previous = (preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID)
        defer { (preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID) = previous }
        preferences.preferOnDeviceUtilityTasks = false
        preferences.defaultUtilityTargetID = nil
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let target = provider.makeTarget(for: provider.models[0])
        var persona = GroupMember(name: "Friend", avatarEmoji: "📚", rolePrompt: "", target: target)
        persona.profileID = UUID()
        let chat = Conversation(title: "Friend", primaryTarget: target)
        chat.assistanceSettings.privatePersona = persona
        context.insert(chat)
        let question = ChatMessage(role: .user, content: "Remember this", sortIndex: 1)
        let answer = ChatMessage(role: .assistant, content: "I will remember", sortIndex: 2)
        answer.parentMessageID = question.id; answer.assistanceMetadata.isPersonaSimulation = true
        question.conversation = chat; answer.conversation = chat
        context.insert(question); context.insert(answer)
        chat.messages = [question, answer]; chat.activeLeafMessageID = answer.id
        try context.save()
        let subject = try #require(FriendMemorySubject.subjects(in: chat).first)
        let entry = AutomaticAIRecipientPlan.Entry(purpose: .friendMemory, friendKey: subject.friendKey, targetID: target.id,
            recipient: "Local", connection: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider), requiresConsent: false)
        let store = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        let engine = ChatRuntime(stream: { _ in
            AsyncThrowingStream { stream in
                stream.yield(.contentDelta(#"{"relationship_summary":"A shared plan","upsert_memories":["Remember this"],"obsolete_memories":[]}"#))
                stream.yield(.done); stream.finish()
            }
        })
        let address = provider.baseURL
        provider.baseURL = "http://127.0.0.1:12345/v1"
        do {
            _ = try await engine.jobs.extractFriendMemoryNow(for: subject, in: chat, providers: [provider], context: context, store: store, manualRecipient: entry)
            Issue.record("Changed connection was accepted")
        } catch { }
        #expect(store.visibleEntries(for: subject).isEmpty)
        provider.baseURL = address
        #expect(try await engine.jobs.extractFriendMemoryNow(for: subject, in: chat, providers: [provider], context: context, store: store, manualRecipient: entry))
    }

    @Test("Voice context includes friend memory only when selected")
    func voiceFriendMemoryRequiresSelection() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let target = provider.makeTarget(for: provider.models[0])
        var persona = GroupMember(name: "Friend", avatarEmoji: "📚", rolePrompt: "Role", target: target)
        persona.profileID = UUID()
        let chat = Conversation(title: "Friend", primaryTarget: target)
        chat.assistanceSettings.privatePersona = persona
        context.insert(chat)
        try context.save()
        let subject = try #require(FriendMemorySubject.subjects(in: chat).first)
        let store = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        _ = store.addEntry("Shared private memory", for: subject)
        let omitted = ConversationVoiceContext(chat: chat, target: target, omitMemory: false, selectedIDs: [],
            context: context, includeFriendMemory: false, friendMemoryStore: store)
        #expect(omitted.friendMemoryText == nil)
        #expect(!omitted.instructions.contains("Shared private memory"))
        let included = ConversationVoiceContext(chat: chat, target: target, omitMemory: false, selectedIDs: [],
            context: context, includeFriendMemory: true, friendMemoryStore: store)
        #expect(included.friendMemoryText?.contains("Shared private memory") == true)
        #expect(included.instructions.contains(try #require(included.friendMemoryText)))
    }

    @Test("Cancelling a manual memory task cancels its actual worker")
    func cancelManualFriendMemoryWorker() async throws {
        let previous = AppPreferences.shared.preferOnDeviceUtilityTasks
        defer { AppPreferences.shared.preferOnDeviceUtilityTasks = previous; OnDeviceAssistantService.resetTestHooks() }
        AppPreferences.shared.preferOnDeviceUtilityTasks = true
        let gate = ManualMemoryCancelGate()
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, _ in try await gate.wait() }
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let target = provider.makeTarget(for: provider.models[0])
        var persona = GroupMember(name: "Friend", avatarEmoji: "📚", rolePrompt: "", target: target)
        persona.profileID = UUID()
        let chat = Conversation(title: "Friend", primaryTarget: target)
        chat.assistanceSettings.privatePersona = persona
        context.insert(chat)
        let question = ChatMessage(role: .user, content: "Remember", sortIndex: 1)
        let answer = ChatMessage(role: .assistant, content: "Yes", sortIndex: 2)
        answer.parentMessageID = question.id; answer.assistanceMetadata.isPersonaSimulation = true
        question.conversation = chat; answer.conversation = chat
        context.insert(question); context.insert(answer)
        chat.messages = [question, answer]; chat.activeLeafMessageID = answer.id
        try context.save()
        let subject = try #require(FriendMemorySubject.subjects(in: chat).first)
        let store = FriendMemoryStore(fileURL: nil, notifySyncChanges: false)
        let engine = ChatRuntime(stream: { _ in
            Issue.record("Cancelled local extraction unexpectedly contacted a provider")
            return AsyncThrowingStream { $0.finish() }
        })
        let task = Task { @MainActor in
            try await engine.jobs.extractFriendMemoryNow(for: subject, in: chat, providers: [provider], context: context, store: store)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await gate.started) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.started)
        await engine.jobs.cancelJobsAndWait(for: chat.id)
        do { _ = try await task.value; Issue.record("Cancelled extraction completed") } catch { }
        #expect(store.visibleSummary(for: subject) == nil)
    }

    @Test("On-device summary batches advance only past text inside the character budget")
    func boundedSummaryCoverage() {
        let messages = (0..<20).map { index in
            ChatMessage(role: .user, content: "Marker-\(index) " + String(repeating: "hello ", count: 147))
        }
        var pending = messages[...]
        while !pending.isEmpty {
            let batch = RollingContextSummaryStore.nextBatch(previousSummary: "Prior facts", messages: pending,
                                                            maximumCharacters: OnDeviceAssistantService.maxOnDeviceInputCharacters)
            #expect(batch.prompt.count <= OnDeviceAssistantService.maxOnDeviceInputCharacters)
            guard batch.count > 0 else { Issue.record("Summary made no progress"); return }
            for message in pending.prefix(batch.count) { #expect(batch.prompt.contains(message.content)) }
            pending = pending.dropFirst(batch.count)
        }
    }

    @Test("Auto-title uses on-device model without invoking cloud stream")
    func autoTitleUsesOnDeviceFirst() async throws {
        let previousPref = AppPreferences.shared.preferOnDeviceUtilityTasks
        defer {
            AppPreferences.shared.preferOnDeviceUtilityTasks = previousPref
            OnDeviceAssistantService.resetTestHooks()
        }

        AppPreferences.shared.preferOnDeviceUtilityTasks = true
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, prompt in
            #expect(prompt.contains("Swift 6"))
            return "「Swift 6 并发实战」"
        }

        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let chat = Conversation(title: Conversation.defaultTitle, primaryTarget: provider.makeTarget(for: provider.models[0]))
        chat.assistanceSettings.autoGenerateTitle = true
        context.insert(chat)
        let u = ChatMessage(role: .user, content: "帮我总结 Swift 6 严格并发的迁移要点", sortIndex: 1)
        let a = ChatMessage(role: .assistant, content: "主要包括 Sendable 隔离与 actor 边界。", sortIndex: 2)
        a.parentMessageID = u.id
        u.conversation = chat
        a.conversation = chat
        context.insert(u)
        context.insert(a)
        chat.messages.append(contentsOf: [u, a])
        chat.activeLeafMessageID = a.id
        try context.save()

        let engine = ChatRuntime(stream: { _ in
            Issue.record("This on-device action unexpectedly contacted a cloud provider")
            return AsyncThrowingStream { $0.finish() }
        })

        let title = await engine.jobs.generateSmartTitle(for: chat, providers: [provider], context: context)
        #expect(title == "Swift 6 并发实战")
        #expect(chat.title == "Swift 6 并发实战")
    }

    @Test("Rolling summary uses on-device model with zero cloud requests and omits third-party consent")
    func rollingSummaryUsesOnDevice() async throws {
        let previousPref = AppPreferences.shared.preferOnDeviceUtilityTasks
        let previousAutoSummary = AppPreferences.shared.autoRollingSummaryEnabled
        let previousBatch = AppPreferences.shared.batchRollingSummaries
        let chatID = UUID()
        defer {
            AppPreferences.shared.preferOnDeviceUtilityTasks = previousPref
            AppPreferences.shared.autoRollingSummaryEnabled = previousAutoSummary
            AppPreferences.shared.batchRollingSummaries = previousBatch
            RollingContextSummaryStore.shared.remove(for: chatID)
            OnDeviceAssistantService.resetTestHooks()
        }

        AppPreferences.shared.preferOnDeviceUtilityTasks = true
        AppPreferences.shared.autoRollingSummaryEnabled = true
        AppPreferences.shared.batchRollingSummaries = false
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, prompt in
            #expect(prompt.contains("Older messages"))
            return "- 用户计划把同步层扩展到 S3/R2\n- 要求保留客户端加密"
        }

        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let chat = Conversation(id: chatID, title: "Sync", contextMessageLimit: 2, primaryTarget: provider.makeTarget(for: provider.models[0]))
        context.insert(chat)
        var parent: UUID? = nil
        for i in 1...4 {
            let msg = ChatMessage(
                role: i % 2 == 1 ? .user : .assistant,
                content: "第 \(i) 条关于 S3/R2 加密同步的讨论内容",
                sortIndex: i
            )
            msg.parentMessageID = parent
            msg.conversation = chat
            chat.messages.append(msg)
            parent = msg.id
        }
        chat.activeLeafMessageID = parent
        try context.save()

        let engine = ChatRuntime(stream: { _ in
            Issue.record("This on-device action unexpectedly contacted a cloud provider")
            return AsyncThrowingStream { $0.finish() }
        })

        // Plan should not require external consent when on-device handles auxiliary tasks.
        let plan = SendTargetPlanner.automaticAIRecipientPlan(
            in: chat,
            providers: [provider],
            answerTargets: [provider.makeTarget(for: provider.models[0])],
            includeAutoTitle: true
        )
        #expect(plan.entries.isEmpty)

        engine.jobs.scheduleRollingSummaryIfNeeded(for: chat, providers: [provider], context: context, automaticAIPlan: plan)
        if let task = engine.jobs.activeSummaryTask(for: chat.id) {
            await task.value
        }

        let saved = RollingContextSummaryStore.shared.summary(for: chat.id)
        #expect(saved?.summaryText.contains("S3/R2") == true)
        #expect(saved?.coveredMessageCount == 2)
    }

    @Test("Friend memory extraction runs locally and applies JSON payload without cloud fallback")
    func friendMemoryUsesOnDevice() async throws {
        let previousPref = AppPreferences.shared.preferOnDeviceUtilityTasks
        defer {
            AppPreferences.shared.preferOnDeviceUtilityTasks = previousPref
            OnDeviceAssistantService.resetTestHooks()
        }

        AppPreferences.shared.preferOnDeviceUtilityTasks = true
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, _ in
            """
            {"relationship_summary":"常一起讨论架构重构。","upsert_memories":["用户偏好纯 Swift 零依赖方案"],"obsolete_memories":[]}
            """
        }

        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let target = provider.makeTarget(for: provider.models[0])
        var persona = GroupMember(name: "鲁迅", avatarEmoji: "🖋️", rolePrompt: "", target: target)
        persona.profileID = UUID()
        let chat = Conversation(title: "鲁迅", primaryTarget: target)
        chat.assistanceSettings.privatePersona = persona
        context.insert(chat)

        let u = ChatMessage(role: .user, content: "我更喜欢纯 Swift 原生方案，不想引入太多第三方依赖。", sortIndex: 1)
        let a = ChatMessage(role: .assistant, content: "甚好，稳扎稳打方能行远。", sortIndex: 2)
        a.parentMessageID = u.id
        a.assistanceMetadata.isPersonaSimulation = true
        u.conversation = chat
        a.conversation = chat
        context.insert(u)
        context.insert(a)
        chat.messages.append(contentsOf: [u, a])
        chat.activeLeafMessageID = a.id
        try context.save()

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("friend-mem-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let memoryStore = FriendMemoryStore(fileURL: tempURL)

        let engine = ChatRuntime(stream: { _ in
            Issue.record("This on-device action unexpectedly contacted a cloud provider")
            return AsyncThrowingStream { $0.finish() }
        })

        let subject = try #require(FriendMemorySubject.subjects(in: chat).first)
        let changed = try await engine.jobs.extractFriendMemoryNow(
            for: subject,
            in: chat,
            providers: [provider],
            context: context,
            store: memoryStore
        )

        #expect(changed == true)
        #expect(memoryStore.visibleSummary(for: subject)?.contains("架构重构") == true)
        #expect(memoryStore.visibleEntries(for: subject).map(\.content).contains("用户偏好纯 Swift 零依赖方案"))
    }

    @Test("A normal chat turn automatically saves only new personal memories and honors a skipped turn")
    func automaticPersonalMemoryFromChat() async throws {
        let preferences = AppPreferences.shared
        let before = (preferences.automaticPersonalMemory, preferences.preferOnDeviceUtilityTasks)
        defer {
            (preferences.automaticPersonalMemory, preferences.preferOnDeviceUtilityTasks) = before
            OnDeviceAssistantService.resetTestHooks()
        }
        preferences.automaticPersonalMemory = true
        preferences.preferOnDeviceUtilityTasks = true
        let content = "I prefer short answers and usually read on an iPad."
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, prompt in
            #expect(prompt.contains(content))
            #expect(!prompt.contains("quoted text") && !prompt.contains("assistant text"))
            return #"["Prefers short answers", "Reads on an iPad", "reads on an ipad"]"#
        }
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        context.insert(provider)
        let chat = Conversation(title: "Memory", primaryTarget: provider.makeTarget(for: provider.models[0]))
        context.insert(chat)
        context.insert(PersonalMemory(content: "Prefers short answers", isEnabled: false))
        try context.save()
        let engine = ChatRuntime(stream: { _ in
            AsyncThrowingStream { events in
                events.yield(.contentDelta("assistant text"))
                events.yield(.done)
                events.finish()
            }
        })
        func send(_ text: String, skipping: Bool) async throws {
            var options = ComposerRequestOptions()
            options.omitMemory = skipping
            let outcome = engine.turns.sendUserMessage(text: text, attachments: [], in: chat, providers: [provider],
                context: context, options: options.forSend(in: chat, quote: "quoted text"))
            #expect(outcome == .sent)
            await engine.sessions.activeGenerationTask(for: chat.id)?.value
            let deadline = ContinuousClock.now + .seconds(4)
            while engine.jobs.hasActiveJobs(for: chat.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!engine.jobs.hasActiveJobs(for: chat.id))
        }
        try await send(content, skipping: false)
        let entries = try context.fetch(FetchDescriptor<PersonalMemory>())
        #expect(entries.filter(\.isEnabled).map(\.content) == ["Reads on an iPad"])
        #expect(entries.count == 2)
        try await send("This turn is private.", skipping: true)
        preferences.automaticPersonalMemory = false
        try await send("Extraction is off.", skipping: false)
        #expect(try context.fetchCount(FetchDescriptor<PersonalMemory>()) == 2)
    }

    @Test("A reviewed model sees only the new user message and extraction honors the memory limit")
    func cloudPersonalMemoryBoundaries() async throws {
        let preferences = AppPreferences.shared
        let before = (preferences.automaticPersonalMemory, preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID)
        defer { (preferences.automaticPersonalMemory, preferences.preferOnDeviceUtilityTasks, preferences.defaultUtilityTargetID) = before }
        preferences.automaticPersonalMemory = true
        preferences.preferOnDeviceUtilityTasks = false
        preferences.defaultUtilityTargetID = nil
        let container = try makeContainer()
        let context = container.mainContext
        let provider = makeProvider()
        let target = provider.makeTarget(for: provider.models[0])
        let chat = Conversation(title: "My chat", primaryTarget: target)
        let message = ChatMessage(role: .user, content: "I prefer Swift and short answers.", sortIndex: 0)
        context.insert(provider)
        context.insert(chat)
        context.insert(message)
        message.conversation = chat
        for index in 1..<PersonalMemory.maximumCount { context.insert(PersonalMemory(content: "Private fact \(index)")) }
        try context.save()
        func extraction(_ plan: AutomaticAIRecipientPlan?) -> PersonalMemoryExtraction? {
            PersonalMemoryExtraction(message: message, conversation: chat, kind: .answer, answerTargets: [target], providers: [provider], plan: plan)
        }
        #expect(extraction(nil) == nil)
        let plan = SendTargetPlanner.automaticAIRecipientPlan(in: chat, providers: [provider], answerTargets: [target], includePersonalMemory: true)
        let job = try #require(extraction(plan))
        try await job.run(in: context) { request in
            #expect(request.messages.map(\.content) == ["I prefer Swift and short answers."])
            #expect(request.messages.allSatisfy { $0.attachments.isEmpty })
            #expect(!request.systemPrompt.contains("Private fact"))
            return AsyncThrowingStream { events in
                events.yield(.contentDelta(#"["Prefers Swift", "Prefers short answers"]"#))
                events.yield(.done)
                events.finish()
            }
        }
        let entries = try context.fetch(FetchDescriptor<PersonalMemory>())
        #expect(entries.count == PersonalMemory.maximumCount)
        #expect(entries.contains { $0.content == "Prefers Swift" })
        let records = try context.fetch(FetchDescriptor<RequestRecord>())
        #expect(records.contains { $0.kind == .personalMemoryExtraction && $0.status == .succeeded })

        preferences.automaticPersonalMemory = false
        preferences.automaticPersonalMemory = true
        await #expect(throws: AppCompliance.RequestChanged.self) {
            try await job.run(in: context) { _ in Issue.record("Revoked job sent a request"); return AsyncThrowingStream { $0.finish() } }
        }
        message.assistanceMetadata.omittedMemory = true
        #expect(extraction(plan) == nil)
    }

    @Test("Personal memory candidate extraction parses JSON array and deduplicates existing memories")
    func personalMemoryCandidateDeduplication() async throws {
        defer { OnDeviceAssistantService.resetTestHooks() }
        OnDeviceAssistantService.setTestHooks(availability: .available) { _, _ in
            """
            ```json
            ["偏好深色主题", "使用 iPad Pro 深度阅读", "偏好深色主题", "关注 Swift 6 并发安全", "第四条应被截断"]
            ```
            """
        }

        let results = try await OnDeviceAssistantService.extractPersonalMemoryCandidates(
            from: "我用 iPad Pro 看书，喜欢深色主题，也关注 Swift 6 并发安全。",
            existingMemories: ["偏好深色主题"]
        )
        #expect(results == ["使用 iPad Pro 深度阅读", "关注 Swift 6 并发安全", "第四条应被截断"])
    }
}
