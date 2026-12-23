import CoreData
import CryptoKit
import SwiftData
import UIKit
import FugueCore
import FugueLLM

/// The prompt and destination are approved together. Shortcuts only supplies a group UUID.
struct ScheduledPrompt: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var instruction = ""
    var input = ""
    var modelID = ""
    var recipientFingerprint = ""
    var destinationConversationID: UUID? = nil
    var nativeSearch: Bool? = nil

    var isComplete: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && instruction.count <= URLReader.maximumCharacters && input.count <= URLReader.maximumCharacters && !modelID.isEmpty
    }
}

@Model final class ScheduledTaskGroup {
    @Attribute(.unique) var id: UUID
    var name: String
    var promptsData: Data
    var revision: UUID
    var consentRevision: String
    var enabled: Bool
    var activationEpoch: UUID? = nil
    @Relationship(deleteRule: .cascade, inverse: \ScheduledGroupRun.group) var runs: [ScheduledGroupRun] = []

    init(id: UUID = UUID(), name: String, prompts: [ScheduledPrompt], consentRevision: String) throws {
        self.id = id
        self.name = name
        self.promptsData = try JSONEncoder().encode(prompts)
        self.revision = UUID()
        self.consentRevision = consentRevision
        self.enabled = true
    }
    func prompts() throws -> [ScheduledPrompt] { try JSONDecoder().decode([ScheduledPrompt].self, from: promptsData) }

    /// Keep approved work and writeback attached to the same plan when only the name changes.
    @discardableResult
    func applyApprovedEdit(name: String, prompts: [ScheduledPrompt], consentRevision: String) throws -> Bool {
        let changed = try self.prompts() != prompts || self.consentRevision != consentRevision
        if changed {
            promptsData = try JSONEncoder().encode(prompts)
            revision = UUID()
            self.consentRevision = consentRevision
        }
        self.name = name
        return changed
    }

    func pause() {
        guard enabled else { return }
        enabled = false
        activationEpoch = UUID()
        // No unsent parts of a paused execution should silently run on resume.
        // Keep generated results attached to this plan so they can still be written back.
        for run in runs where !run.finished && run.revision == revision {
            for step in run.steps where step.state == .pending {
                step.state = .interrupted
            }
        }
    }

    func resume(defaults: UserDefaults = AppCompliance.consentDefaults) throws {
        try AppCompliance.requireConsent(defaults: defaults)
        guard consentRevision == AppCompliance.consentRevision(defaults: defaults) else {
            throw ScheduledGroupError.authorization
        }
        guard !enabled else { return }
        activationEpoch = UUID()
        enabled = true
    }

    var destinationConversationID: UUID? {
        (try? prompts())?.first?.destinationConversationID
    }
}

@Model final class ScheduledGroupRun {
    #Index<ScheduledGroupRun>([\.date])
    var date: Date
    var revision: UUID
    var finished: Bool
    var group: ScheduledTaskGroup?
    @Relationship(deleteRule: .cascade, inverse: \ScheduledStepResult.run) var steps: [ScheduledStepResult] = []

    init(group: ScheduledTaskGroup) {
        self.date = Date()
        self.revision = group.revision
        self.finished = false
        self.group = group
    }
}

enum ScheduledStepState: String {
    case pending, running, succeeded, failed, interrupted
}

enum ScheduledDeliveryState: String {
    case notRequired, pending, written, missing
}

@Model final class ScheduledStepResult {
    #Index<ScheduledStepResult>([\.position])
    var position: Int
    var title: String
    var stateRaw: String
    var output: String
    var deliveryStateRaw: String? = nil
    var run: ScheduledGroupRun?

    init(title: String, position: Int, run: ScheduledGroupRun) {
        self.title = title
        self.position = position
        self.stateRaw = ScheduledStepState.pending.rawValue
        self.output = ""
        self.run = run
    }

    var deliveryState: ScheduledDeliveryState? {
        get { deliveryStateRaw.flatMap(ScheduledDeliveryState.init(rawValue:)) }
        set { deliveryStateRaw = newValue?.rawValue }
    }

    var state: ScheduledStepState {
        get { ScheduledStepState(rawValue: stateRaw) ?? .interrupted }
        set { stateRaw = newValue.rawValue }
    }
}

enum ScheduledGroupSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] {
        [ScheduledTaskGroup.self, ScheduledGroupRun.self, ScheduledStepResult.self]
    }
}

enum ScheduledGroupMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [ScheduledGroupSchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}

@MainActor enum ScheduledGroupStorage {
    private static var cached: ModelContainer?

    static func container() throws -> ModelContainer {
        if let cached { return cached }
        let directory = URL.applicationSupportDirectory.appendingPathComponent("ScheduledTaskGroups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // An unattended execution grant belongs only to the installation where the user approved it.
        var localDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? localDirectory.setResourceValues(values)
        let storeURL = directory.appending(path: "groups.store")
        try PersistenceController.restoreInterruptedArchive(at: storeURL)
        let schema = Schema(versionedSchema: ScheduledGroupSchemaV1.self)
        let config = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
        let container: ModelContainer
        do {
            container = try ModelContainer(for: schema, migrationPlan: ScheduledGroupMigrationPlan.self, configurations: config)
        } catch {
            guard PersistenceController.shouldRebuildCorruptedStore(
                after: error, storeURL: storeURL, isProtectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            ) else { throw error }
            _ = try PersistenceController.backupStoreFiles(at: storeURL)
            container = try ModelContainer(for: schema, migrationPlan: ScheduledGroupMigrationPlan.self, configurations: config)
        }
        cached = container
        return container
    }

    static func group(_ id: UUID, in context: ModelContext) throws -> ScheduledTaskGroup {
        let query = FetchDescriptor<ScheduledTaskGroup>(predicate: #Predicate { $0.id == id })
        guard let group = try context.fetch(query).first else { throw ScheduledGroupError.authorization }
        return group
    }

    static func providerContainer() throws -> ModelContainer {
        let normal = AppRuntime.persistence.container
        if PersistenceController.canCommitUserData(in: normal.mainContext) { return normal }
        guard !UIApplication.shared.isProtectedDataAvailable else { throw SystemEntryError.storage }
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false, cloudKitDatabase: .none)
        return try openCurrentProviderStore(schema: schema, config: config)
    }

    // A cold locked launch uses a recovery container for the UI. Open an existing current-version
    // database for provider lookup and the request ledger, without invoking store recovery or migration.
    static func openCurrentProviderStore(schema: Schema, config: ModelConfiguration) throws -> ModelContainer {
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: config.url)
        guard metadata[NSStoreModelVersionIdentifiersKey] as? [String] == [CurrentSchema.versionIdentifier.description]
        else { throw SystemEntryError.storage }
        return try ModelContainer(for: schema, configurations: config)
    }
}

enum ScheduledNativeSearch {
    static func isEligible(_ provider: ProviderConfig) -> Bool {
        guard !provider.usesChatGPTPlan, provider.protocolType == .openAIResponses,
              let url = try? EndpointResolver.chatEndpoint(baseURL: provider.baseURL, protocolType: provider.protocolType),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.openai.com",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return url.path == "/v1/responses"
    }

    static func trustedSource(_ raw: String) -> URL? {
        guard raw.utf8.count <= 4096, let url = URL(string: raw),
              (try? URLReader.validate(url)) != nil else { return nil }
        return url
    }

    static func render(_ output: ModelTaskOutput) throws -> String {
        guard !output.groundingSources.isEmpty else { throw ScheduledGroupError.noGrounding }
        let heading = String(localized: "服务商返回的联网来源")
        let links = output.groundingSources.enumerated().map { index, url in
            let target = url.absoluteString.replacingOccurrences(of: "<", with: "%3C")
                .replacingOccurrences(of: ">", with: "%3E")
            return "\(index + 1). [\(url.host ?? "HTTPS")](<\(target)>)"
        }
        return output.text + "\n\n**" + heading + "**\n" + links.joined(separator: "\n")
    }
}

enum ScheduledGroupError: LocalizedError {
    case authorization, busy, incomplete, missingDestination, readOnlyDestination, noGrounding
    var errorDescription: String? {
        switch self {
        case .authorization: String(localized: "请在夜奔中重新授权任务组。", table: "TaskGroups")
        case .noGrounding: String(localized: "本次未收到可核对的联网来源；未把回复写入对话。")
        case .missingDestination: String(localized: "任务的原对话已不存在，结果未写入其他对话。")
        case .readOnlyDestination: String(localized: "暂时无法写入原对话。结果已保留，下次运行将先重试写入。")
        case .busy: String(localized: "该任务组正在运行。", table: "TaskGroups")
        case .incomplete: String(localized: "部分任务未完成，请在夜奔查看运行记录。", table: "TaskGroups")
        }
    }
}

enum ScheduledFailureReason: String {
    case authorization = "task-error:authorization"
    case noGrounding = "task-error:no-grounding"
    case missingDestination = "task-error:missing-destination"
    case readOnlyDestination = "task-error:read-only-destination"
    case connectivity = "task-error:connectivity"
    case providerAccess = "task-error:provider-access"
    case rateLimited = "task-error:rate-limited"
    case providerUnavailable = "task-error:provider-unavailable"
    case unknown = "task-error:unknown"

    static func classify(_ error: any Error) -> Self {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .connectivity
            default: break
            }
        }
        if let llmError = error as? LLMError, case .httpError(let status, _) = llmError {
            switch status {
            case 401, 403: return .providerAccess
            case 429: return .rateLimited
            case 500...599: return .providerUnavailable
            default: break
            }
        }
        guard let error = error as? ScheduledGroupError else { return .unknown }
        switch error {
        case .authorization: return .authorization
        case .noGrounding: return .noGrounding
        case .missingDestination: return .missingDestination
        case .readOnlyDestination: return .readOnlyDestination
        case .busy, .incomplete: return .unknown
        }
    }

    var localizedMessage: String {
        switch self {
        case .authorization: ScheduledGroupError.authorization.localizedDescription
        case .noGrounding: ScheduledGroupError.noGrounding.localizedDescription
        case .missingDestination: ScheduledGroupError.missingDestination.localizedDescription
        case .readOnlyDestination: String(localized: "原对话暂时不可写，请检查后再运行。", table: "TaskStatus")
        case .connectivity: String(localized: "网络连接失败，请检查网络后重试。", table: "TaskStatus")
        case .providerAccess: String(localized: "服务商拒绝访问，请检查模型连接或权限。", table: "TaskStatus")
        case .rateLimited: String(localized: "服务商限制请求，请稍后重试。", table: "TaskStatus")
        case .providerUnavailable: String(localized: "服务商暂时不可用，请稍后重试。", table: "TaskStatus")
        case .unknown: String(localized: "任务未完成，未显示服务商原始错误。", table: "TaskStatus")
        }
    }
}

@MainActor @Observable final class ScheduledGroupRunner {
    static let shared = ScheduledGroupRunner()
    private(set) var active = Set<UUID>()
    typealias Check = @MainActor @Sendable () throws -> Void
    typealias Execute = @MainActor (ScheduledPrompt, @escaping Check) async throws -> String

    private static func execute(_ prompt: ScheduledPrompt, in context: ModelContext, check: @escaping Check,
                                onOutputSize: ((Int) -> Void)?) async throws -> String {
        let parts = prompt.modelID.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { throw ScheduledGroupError.authorization }
        let query = FetchDescriptor<ProviderConfig>(predicate: #Predicate { $0.id == id })
        guard let provider = try context.fetch(query).first, provider.hasConfiguredChatAPI,
              let spec = provider.enabledModels.first(where: { $0.id == parts[1] }),
              AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider) == prompt.recipientFingerprint else {
            throw ScheduledGroupError.authorization
        }
        let model = TaskModel(provider: provider, spec: spec)
        let target = provider.makeTarget(for: spec)
        let now = Date()
        var instruction = if prompt.destinationConversationID != nil {
            PromptTemplateEngine.renderChatSystemPrompt(prompt.instruction, target: target, now: now)
        } else {
            PromptTemplateEngine.render(prompt.instruction, target: target, now: now)
        }
        let usesNativeSearch = prompt.nativeSearch == true
        if usesNativeSearch {
            guard prompt.destinationConversationID != nil, ScheduledNativeSearch.isEligible(provider) else {
                throw ScheduledGroupError.authorization
            }
            instruction += "\n\nUse the provider's web search to verify current facts. For market data include the observation time and currency. If you cannot verify a claim with a source, say so instead of inventing a price or a link. The app will attach actual sources; do not generate a separate sources list."
        } else if prompt.destinationConversationID != nil {
            instruction += "\n\nThis scheduled conversation task has no live web or market-data access. Do not claim to have searched, quote a current price from memory, or invent sources. If the task needs live facts, state that you could not verify them."
        }
        let input = PromptTemplateEngine.render(prompt.input, target: target, now: now)
        let result = try await model.run(instruction, input: input, enableNativeSearch: usesNativeSearch,
                                         conversationID: prompt.destinationConversationID ?? UUID(),
                                         kind: .shortcut, authorization: check, onOutputSize: onOutputSize)
        return usesNativeSearch ? try ScheduledNativeSearch.render(result) : result.text
    }

    func run(_ group: ScheduledTaskGroup, in context: ModelContext, defaults: UserDefaults = AppCompliance.consentDefaults,
             providerContext: ModelContext? = nil, progress: Progress? = nil, execute: Execute? = nil) async throws {
        let id = group.id
        guard active.insert(id).inserted else { throw ScheduledGroupError.busy }
        defer { active.remove(id) }
        let revision = group.revision
        let epoch = group.activationEpoch
        let check: Check = {
            try Task.checkCancellation()
            try AppCompliance.requireConsent(defaults: defaults)
            guard group.modelContext != nil, !group.isDeleted, group.enabled, group.revision == revision, group.activationEpoch == epoch,
                  group.consentRevision == AppCompliance.consentRevision(defaults: defaults) else {
                throw ScheduledGroupError.authorization
            }
            // A Shortcut and the settings UI may hold separate SwiftData contexts.
            // Re-read the committed authorization rather than trusting a cached object.
            let reader = ModelContext(context.container)
            let query = FetchDescriptor<ScheduledTaskGroup>(predicate: #Predicate { $0.id == id })
            guard let current = try reader.fetch(query).first,
                  current.enabled, current.revision == revision, current.activationEpoch == epoch,
                  current.consentRevision == AppCompliance.consentRevision(defaults: defaults) else {
                throw ScheduledGroupError.authorization
            }
        }
        try check()
        let prompts = try group.prompts()
        guard !prompts.isEmpty, prompts.allSatisfy(\.isComplete) else { throw ScheduledGroupError.authorization }
        let run: ScheduledGroupRun
        if let prior = group.runs.first(where: { !$0.finished && $0.revision == revision }) {
            run = prior
            // A killed process may already have sent the request. Never replay that step silently.
            for step in run.steps where step.state == .running { step.state = .interrupted }
        } else {
            run = ScheduledGroupRun(group: group)
            context.insert(run)
            for (index, prompt) in prompts.enumerated() {
                context.insert(ScheduledStepResult(title: prompt.title, position: index, run: run))
            }
        }
        try checkpoint(context)
        progress?.totalUnitCount = Int64(prompts.count)
        progress?.completedUnitCount = Int64(run.steps.filter { $0.state != .pending }.count)
        progress?.localizedDescription = String(localized: "运行任务组", table: "TaskGroups")
        var contextForModels = providerContext
        let execute: Execute = execute ?? { prompt, check in
            let context = try contextForModels ?? ScheduledGroupStorage.providerContainer().mainContext
            contextForModels = context
            var lastReport: ContinuousClock.Instant?
            let report: ((Int) -> Void)? = progress.map { progress in
                { bytes in
                    let now = ContinuousClock.now
                    if let lastReport, now - lastReport < .seconds(1) { return }
                    lastReport = now
                    progress.localizedAdditionalDescription = String(localized: "已接收 \(bytes) 字节", table: "TaskGroups")
                }
            }
            if let id = prompt.destinationConversationID {
                _ = try Self.destination(id, in: context)
            }
            return try await Self.execute(prompt, in: context, check: check, onOutputSize: report)
        }
        for step in run.steps.sorted(by: { $0.position < $1.position }) where step.state == .pending {
            try check()
            guard prompts.indices.contains(step.position) else { throw SystemEntryError.storage }
            progress?.localizedAdditionalDescription = nil
            step.state = .running
            try checkpoint(context)
            do {
                let output = try await execute(prompts[step.position], check)
                step.output = output
                step.deliveryState = prompts[step.position].destinationConversationID == nil ? .notRequired : .pending
                step.state = .succeeded
            } catch {
                if error is CancellationError || Task.isCancelled {
                    step.state = .interrupted
                    try checkpoint(context)
                    throw CancellationError()
                }
                step.output = ScheduledFailureReason.classify(error).rawValue
                step.state = .failed
            }
            try checkpoint(context)
            if let progress { progress.completedUnitCount += 1 }
        }
        // Commit the model output first. If writing the conversation fails, retry delivery only;
        // never resend a succeeded request. IDs are deterministic across a process restart.
        for step in run.steps.sorted(by: { $0.position < $1.position }) where step.state == .succeeded {
            guard prompts.indices.contains(step.position) else { throw SystemEntryError.storage }
            let prompt = prompts[step.position]
            guard let destinationID = prompt.destinationConversationID,
                  step.deliveryState != .written, step.deliveryState != .missing else { continue }
            try check()
            if step.deliveryState == nil {
                step.deliveryState = .pending
                try checkpoint(context)
            }
            do {
                let context = try contextForModels ?? ScheduledGroupStorage.providerContainer().mainContext
                contextForModels = context
                let copy = ModelContext(context.container)
                try Self.deliver(step.output, title: step.title, to: destinationID,
                                 messageID: Self.deliveredMessageID(group: id, run: run, position: step.position), in: copy)
                step.deliveryState = .written
            } catch ScheduledGroupError.missingDestination {
                // Keep the generated result in history; never write to another conversation.
                step.deliveryState = .missing
            }
            try checkpoint(context)
        }
        try check()
        run.finished = true
        try checkpoint(context)
        if run.steps.contains(where: { $0.deliveryState == .missing }) { throw ScheduledGroupError.missingDestination }
        if run.steps.contains(where: { $0.state != .succeeded }) { throw ScheduledGroupError.incomplete }
    }

    private static func destination(_ id: UUID, in context: ModelContext) throws -> Conversation {
        guard PersistenceController.canCommitUserData(in: context) else { throw ScheduledGroupError.readOnlyDestination }
        let descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        guard let chat = try context.fetch(descriptor).first, !chat.isDeleted else {
            throw ScheduledGroupError.missingDestination
        }
        return chat
    }

    private static func deliveredMessageID(group: UUID, run: ScheduledGroupRun, position: Int) -> UUID {
        let name = "fugue-scheduled-result-v1|\(group.uuidString)|\(run.revision.uuidString)|\(run.date.timeIntervalSinceReferenceDate.bitPattern)|\(position)"
        let b = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func deliver(_ output: String, title: String, to destinationID: UUID,
                        messageID: UUID, in context: ModelContext) throws {
        let chat = try destination(destinationID, in: context)
        let existing = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.id == messageID })
        if let message = try context.fetch(existing).first {
            guard message.conversation?.id == destinationID else { throw SystemEntryError.storage }
            return
        }
        guard !chat.messages.contains(where: \.isStreaming) else { throw ScheduledGroupError.readOnlyDestination }
        let label = String(localized: "定时任务结果")
        let reply = ChatMessage(id: messageID, role: .assistant,
                                content: "\(label)：\(title)\n\n\(output)",
                                sortIndex: chat.nextMessageSortIndex())
        if ConversationTree.usesTree(chat) {
            reply.parentMessageID = ConversationTree.currentAnchorID(in: chat) ?? ConversationTree.virtualRootID
            chat.activeLeafMessageID = reply.id
        }
        context.insert(reply)
        reply.conversation = chat
        if !chat.messages.contains(where: { $0.id == messageID }) { chat.messages.append(reply) }
        do {
            try AppEnvironment.shared.chat.mutations.saveConversationChanges(chat, context: context)
        } catch {
            context.rollback()
            throw error
        }
    }

    private func checkpoint(_ context: ModelContext) throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}
