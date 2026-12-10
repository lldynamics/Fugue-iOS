import CoreData
import SwiftData
import UIKit

/// The prompt and destination are approved together. Shortcuts only supplies a group UUID.
struct ScheduledPrompt: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var instruction = ""
    var input = ""
    var modelID = ""
    var recipientFingerprint = ""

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
}

@Model final class ScheduledGroupRun {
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

@Model final class ScheduledStepResult {
    var position: Int
    var title: String
    var stateRaw: String
    var output: String
    var run: ScheduledGroupRun?

    init(title: String, position: Int, run: ScheduledGroupRun) {
        self.title = title
        self.position = position
        self.stateRaw = ScheduledStepState.pending.rawValue
        self.output = ""
        self.run = run
    }

    var state: ScheduledStepState {
        get { ScheduledStepState(rawValue: stateRaw) ?? .interrupted }
        set { stateRaw = newValue.rawValue }
    }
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
        try localDirectory.setResourceValues(values)
        let schema = Schema([ScheduledTaskGroup.self, ScheduledGroupRun.self, ScheduledStepResult.self])
        let config = ModelConfiguration(schema: schema, url: directory.appending(path: "groups.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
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

enum ScheduledGroupError: LocalizedError {
    case authorization, busy, incomplete
    var errorDescription: String? {
        switch self {
        case .authorization: String(localized: "请在夜奔中重新授权任务组。", table: "TaskGroups")
        case .busy: String(localized: "该任务组正在运行。", table: "TaskGroups")
        case .incomplete: String(localized: "部分任务未完成，请在夜奔查看运行记录。", table: "TaskGroups")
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
        let instruction = PromptTemplateEngine.render(prompt.instruction, target: target, now: now)
        let input = PromptTemplateEngine.render(prompt.input, target: target, now: now)
        return try await model.run(instruction, input: input, kind: .shortcut, authorization: check, onOutputSize: onOutputSize).text
    }

    func run(_ group: ScheduledTaskGroup, in context: ModelContext, defaults: UserDefaults = AppCompliance.consentDefaults,
             providerContext: ModelContext? = nil, progress: Progress? = nil, execute: Execute? = nil) async throws {
        let id = group.id
        guard active.insert(id).inserted else { throw ScheduledGroupError.busy }
        defer { active.remove(id) }
        let revision = group.revision
        let check: Check = {
            try Task.checkCancellation()
            try AppCompliance.requireConsent(defaults: defaults)
            guard group.modelContext != nil, !group.isDeleted, group.enabled, group.revision == revision,
                  group.consentRevision == AppCompliance.consentRevision(defaults: defaults) else {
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
                step.state = .succeeded
            } catch {
                if error is CancellationError || Task.isCancelled {
                    step.state = .interrupted
                    try checkpoint(context)
                    throw CancellationError()
                }
                step.output = error.localizedDescription
                step.state = .failed
            }
            try checkpoint(context)
            if let progress { progress.completedUnitCount += 1 }
        }
        run.finished = true
        try checkpoint(context)
        if run.steps.contains(where: { $0.state != .succeeded }) { throw ScheduledGroupError.incomplete }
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
