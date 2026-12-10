import FuguePersistence
import SwiftData
import SwiftUI

enum BackupDataGroup: String, CaseIterable, Identifiable {
    case conversations, books, people, memories, friendMemories, providers, requests, english, credentials, drafts, modelEvaluations
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .conversations: "对话与消息"
        case .books: "书架、进度与摘录"
        case .people: "助手与人物档案"
        case .memories: "个人长期记忆"
        case .friendMemories: "好友记忆"
        case .providers: "服务商与模型"
        case .requests: "用量记录"
        case .english: "英语学习资料"
        case .credentials: "连接凭据"
        case .drafts: "未发送草稿"
        case .modelEvaluations: "模型评估记录"
        }
    }
}

@MainActor
struct BackupRecoveryPlan: Identifiable {
    struct ConnectionReview {
        var restoreS3 = false
        var restoreSearxng = false
    }
    enum Content {
        case plain(BackupService.DecodedBackup)
        case encrypted(EncryptedBackupService.FullPayload)
    }

    let id = UUID()
    let content: Content
    let staging: BackupBlobStaging?
    var counts: [BackupDataGroup: Int] = [:]
    var existingConversations = 0
    var existingProviders = 0
    var credentialConflicts: [String] = []
    var skippedCredentialCount = 0
    var originalPDFCount = 0
    var annotationCount = 0
    var readingPositionCount = 0
    var memoryCollectionCount = 0
    var conflictingDrafts = 0
    var previouslyRecoveredDrafts = 0
    var unreadableDrafts = 0
    var requiresManualConnectionSetup = false

    init(_ content: Content, in context: ModelContext, draftStore: ChatDraftStore? = nil, staging: BackupBlobStaging? = nil) throws {
        self.staging = staging
        self.content = content
        let archive: BackupArchive
        let localProviders = try context.fetch(FetchDescriptor<ProviderConfig>())
        switch content {
        case .plain(.legacy(let chats)):
            counts[.conversations] = chats.count
            return
        case .plain(.full(let full)):
            archive = full
        case .encrypted(let full):
            archive = full.archive
            requiresManualConnectionSetup = full.s3SyncConfig != nil || full.s3SyncSecrets != nil || full.searxngBaseURL != nil
            let chatIDs = Set(archive.conversations.map(\.id))
            let drafts = (full.drafts ?? [:]).filter { chatIDs.contains($0.key) && !$0.value.isEmpty }
            counts[.drafts] = drafts.count
            let store = draftStore ?? (context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) ? nil : ChatDraftStore.shared)
            if let store {
                for (id, draft) in drafts {
                    do {
                        switch try EncryptedBackupService.draftRecoveryTarget(for: draft, id: id, store: store, in: context) {
                        case .separate: conflictingDrafts += 1
                        case .previouslyRecovered: previouslyRecoveredDrafts += 1
                        case .original, .unchanged: break
                        }
                    } catch { unreadableDrafts += 1 }
                }
            }
            let byID = Dictionary(uniqueKeysWithValues: localProviders.map { ($0.id, $0) })
            let archived = Dictionary(archive.providers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var credentialCount = (full.tavilyAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
                + (full.extraSearchSecrets?.values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count ?? 0)
                + (full.mcpBearerTokens?.values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count ?? 0)
                + ((full.s3SyncConfig != nil && full.s3SyncSecrets?.isEmpty == false) ? 1 : 0)
                + ((full.searxngBaseURL?.isEmpty == false) ? 1 : 0)
            for bundle in full.providerSecrets {
                let id = bundle.providerID
                let match = EncryptedBackupService.credentialMatch(bundle, source: archived[id], local: byID[id])
                credentialCount += match.totalCount
                if match.skippedCount > 0 {
                    skippedCredentialCount += match.skippedCount
                    credentialConflicts.append(byID[id]?.name ?? archived[id]?.name ?? id.uuidString)
                }
            }
            counts[.credentials] = credentialCount
        }
        counts[.conversations] = archive.conversations.count
        counts[.books] = archive.books?.count ?? 0
        originalPDFCount = archive.books?.filter { $0.originalPDFDigest != nil || $0.originalPDFData != nil }.count ?? 0
        annotationCount = archive.annotations?.count ?? 0
        readingPositionCount = archive.shelfPositions?.count ?? 0
        counts[.people] = archive.presets.count + (archive.personaProfiles?.count ?? 0)
        counts[.memories] = archive.memories?.count ?? 0
        counts[.friendMemories] = archive.friendMemories?.records.count ?? 0
        memoryCollectionCount = archive.memoryCollections?.count ?? 0
        counts[.providers] = archive.providers.count
        counts[.requests] = archive.requests?.count ?? 0
        counts[.english] = archive.englishCoach == nil ? 0 : 1
        counts[.modelEvaluations] = (archive.blindCases?.count ?? 0) + (archive.capabilityProbes?.count ?? 0)
        let existingIDs = Set(try context.fetch(FetchDescriptor<Conversation>()).map(\.id))
        existingConversations = archive.conversations.filter { existingIDs.contains($0.id) }.count
        let savedProviderIDs = Set(localProviders.map(\.id))
        existingProviders = archive.providers.filter { savedProviderIDs.contains($0.id) }.count
    }

    var groups: [BackupDataGroup] {
        BackupDataGroup.allCases.filter {
            (counts[$0] ?? 0) > 0 || ($0 == .books && (annotationCount > 0 || readingPositionCount > 0)) ||
            ($0 == .memories && memoryCollectionCount > 0)
        }
    }

    static func filteredArchive(_ archive: BackupArchive, selected: Set<BackupDataGroup>) -> BackupArchive {
        var copy = archive
        if !selected.contains(.conversations) { copy.conversations = [] }
        if !selected.contains(.books) { copy.books = nil; copy.annotations = nil; copy.shelfPositions = nil }
        if !selected.contains(.people) { copy.presets = []; copy.personaProfiles = nil }
        if !selected.contains(.memories) { copy.memories = nil; copy.memoryCollections = nil }
        if !selected.contains(.providers) { copy.providers = []; copy.mcpServers = nil }
        if !selected.contains(.requests) { copy.requests = nil }
        if !selected.contains(.friendMemories) { copy.friendMemories = nil }
        if !selected.contains(.english) { copy.englishCoach = nil }
        if !selected.contains(.modelEvaluations) { copy.blindCases = nil; copy.capabilityProbes = nil }
        return copy
    }

    func prepareBlobFiles(for selected: Set<BackupDataGroup>) async throws {
        guard let staging else { return }
        switch content {
        case .plain(.legacy): return
        case .plain(.full(let archive)):
            try await staging.prepare(for: Self.filteredArchive(archive, selected: selected), drafts: nil)
        case .encrypted(let payload):
            let drafts = selected.contains(.drafts) && selected.contains(.conversations) ? payload.drafts : nil
            try await staging.prepare(for: Self.filteredArchive(payload.archive, selected: selected), drafts: drafts)
        }
    }

    func apply(_ selected: Set<BackupDataGroup>, in context: ModelContext, knowledgeStore: PresetKnowledgeStore = .shared,
               connections: ConnectionReview = .init()) throws -> ImportSummary {
        switch content {
        case .plain(.legacy(let chats)):
            return try BackupService.apply(.legacy(selected.contains(.conversations) ? chats : []), to: context, knowledgeStore: knowledgeStore)
        case .plain(.full(let archive)):
            let selectedArchive = Self.filteredArchive(archive, selected: selected)
            return try BackupService.apply(.full(selectedArchive), to: context, knowledgeStore: knowledgeStore, staging: staging)
        case .encrypted(var payload):
            payload.archive = Self.filteredArchive(payload.archive, selected: selected)
            if !selected.contains(.credentials) {
                payload.providerSecrets = []
                payload.tavilyAPIKey = ""
                payload.extraSearchSecrets = nil
                payload.searxngBaseURL = nil
                payload.mcpBearerTokens = nil
                payload.s3SyncConfig = nil
                payload.s3SyncSecrets = nil
            } else if !selected.contains(.providers) {
                payload.providerSecrets = []
                payload.mcpBearerTokens = nil
            }
            if !selected.contains(.drafts) || !selected.contains(.conversations) { payload.drafts = nil }
            var summary = try EncryptedBackupService.applyDecryptedPayload(payload, to: context, knowledgeStore: knowledgeStore, staging: staging)
            if selected.contains(.credentials) && connections.restoreS3 {
                if !S3SyncCredentialsStore.restoreFromEncryptedBackup(config: payload.s3SyncConfig,
                                                                       secrets: payload.s3SyncSecrets,
                                                                       approvedDestination: true) {
                    summary.credentialConflicts.append("S3")
                }
            }
            if selected.contains(.credentials) && connections.restoreSearxng,
               let address = payload.searxngBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               (try? WebSearchClient.validatedSearXNGEndpoint(address)) != nil {
                if AppPreferences.shared.searxngBaseURL.isEmpty {
                    AppPreferences.shared.searxngBaseURL = address
                } else if !WebSearchClient.sameSearXNGDestination(AppPreferences.shared.searxngBaseURL, address) {
                    summary.credentialConflicts.append("SearXNG")
                }
                if WebSearchClient.sameSearXNGDestination(address, AppPreferences.shared.searxngBaseURL) {
                    WebSearchClient.restoreExtraSearchSecrets(payload.extraSearchSecrets, sourceSearXNG: address)
                    summary.credentialConflicts.removeAll { $0 == "SearXNG 令牌目标未确认" }
                }
            }
            return summary
        }
    }
}

struct BackupRecoverySheet: View {
    let plan: BackupRecoveryPlan
    let onRestore: (Set<BackupDataGroup>, BackupRecoveryPlan.ConnectionReview) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<BackupDataGroup>
    @State private var connections = BackupRecoveryPlan.ConnectionReview()

    init(plan: BackupRecoveryPlan, onRestore: @escaping (Set<BackupDataGroup>, BackupRecoveryPlan.ConnectionReview) -> Void) {
        self.plan = plan
        self.onRestore = onRestore
        _selected = State(initialValue: Set(plan.groups))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(plan.groups) { group in
                        Toggle(isOn: Binding(get: { selected.contains(group) }, set: { enable in
                            if enable {
                                selected.insert(group)
                                if group == .drafts { selected.insert(.conversations) }
                                if group == .credentials, plan.groups.contains(.providers) { selected.insert(.providers) }
                            } else {
                                selected.remove(group)
                                if group == .conversations { selected.remove(.drafts) }
                                if group == .providers { selected.remove(.credentials) }
                            }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(group.title)
                                    if group != .books && (group != .memories || plan.memoryCollectionCount == 0) {
                                        Spacer()
                                        Text("\(plan.counts[group] ?? 0)").foregroundStyle(.secondary)
                                    }
                                }
                                if group == .books {
                                    Text("书籍 \(plan.counts[.books] ?? 0) 本 · 摘录 \(plan.annotationCount) 条 · 阅读位置 \(plan.readingPositionCount) 处")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if group == .books && plan.originalPDFCount > 0 {
                                    Text("含原版 PDF \(plan.originalPDFCount) 份").font(.caption).foregroundStyle(.secondary)
                                }
                                if group == .memories && plan.memoryCollectionCount > 0 {
                                    Text("记忆 \(plan.counts[.memories] ?? 0) 条 · 集合 \(plan.memoryCollectionCount) 个")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if group == .drafts {
                                    if plan.conflictingDrafts > 0 {
                                        Text("与本机不同，将单独找回 \(plan.conflictingDrafts) 份").font(.caption).foregroundStyle(.secondary)
                                    }
                                    if plan.previouslyRecoveredDrafts > 0 {
                                        Text("已有找回版本 \(plan.previouslyRecoveredDrafts) 份，将跳过").font(.caption).foregroundStyle(.secondary)
                                    }
                                    if plan.unreadableDrafts > 0 {
                                        Text("暂时无法读取 \(plan.unreadableDrafts) 份本机草稿").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("选择要恢复的资料")
                } footer: {
                    Text("恢复会补回缺失项目。已有对话会合并缺少的消息和分支，已有草稿会保留。")
                }
                if plan.existingConversations > 0 || plan.existingProviders > 0 || (selected.contains(.credentials) && plan.skippedCredentialCount > 0) {
                    Section("与本机的重合项目") {
                        if plan.existingConversations > 0 { Text("可合并的已有对话：\(plan.existingConversations)") }
                        if plan.existingProviders > 0 { Text("将保留本机配置的服务商：\(plan.existingProviders)") }
                        if selected.contains(.credentials), plan.skippedCredentialCount > 0 {
                            Text("连接或私密请求头不匹配，将跳过 \(plan.skippedCredentialCount) 个凭据：\(plan.credentialConflicts.joined(separator: "、"))")
                        }
                    }
                }
                if plan.groups.isEmpty { Text("备份中没有需要导入的内容。") }
                if plan.requiresManualConnectionSetup, selected.contains(.credentials), case .encrypted(let payload) = plan.content {
                    Section("连接设置") {
                        Text("S3 和 SearXNG 连接地址不会自动恢复，请在设置中重新确认连接及所需凭据。")
                        if let config = payload.s3SyncConfig, let secrets = payload.s3SyncSecrets,
                           let passphrase = secrets["passphrase"], let accessKey = secrets["accessKey"],
                           let secret = secrets["secretKey"], !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           !accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           FugueV2Crypto.isValidExportPassword(passphrase), (try? config.validatedEndpointURL()) != nil {
                            DisclosureGroup("查看并确认 S3 连接") {
                                LabeledContent("Endpoint") { Text(verbatim: config.endpointURL).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                LabeledContent("Bucket") { Text(verbatim: config.bucket).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                LabeledContent("Region") { Text(verbatim: config.region).fixedSize(horizontal: false, vertical: true) }
                                LabeledContent("同步前缀") { Text(verbatim: config.normalizedPrefix).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                LabeledContent("Access Key ID") { Text(verbatim: accessKey).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                LabeledContent("Secret Access Key") { Text(verbatim: secret).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                Text(verbatim: config.usePathStyle ? "Path-Style" : "Virtual-Hosted")
                                LabeledContent("端到端同步加密密码") {
                                    Text(verbatim: passphrase).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                }
                                Toggle("信任此 S3 连接并恢复凭据", isOn: $connections.restoreS3)
                            }
                        } else if payload.s3SyncConfig != nil || payload.s3SyncSecrets != nil {
                            DisclosureGroup("查看旧版或不完整的 S3 配置") {
                                Text("此配置不能直接恢复。请复制需要的字段，在同步设置中手动配置安全连接。")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let config = payload.s3SyncConfig {
                                    LabeledContent("Endpoint") { Text(verbatim: config.endpointURL).textSelection(.enabled) }
                                    LabeledContent("Bucket") { Text(verbatim: config.bucket).textSelection(.enabled) }
                                    LabeledContent("Region") { Text(verbatim: config.region).textSelection(.enabled) }
                                    LabeledContent("同步前缀") { Text(verbatim: config.normalizedPrefix).textSelection(.enabled) }
                                }
                                if let secrets = payload.s3SyncSecrets {
                                    if let value = secrets["accessKey"] {
                                        LabeledContent("Access Key ID") { Text(verbatim: value).textSelection(.enabled) }
                                    }
                                    if let value = secrets["secretKey"] {
                                        LabeledContent("Secret Access Key") { Text(verbatim: value).textSelection(.enabled) }
                                    }
                                    if let value = secrets["passphrase"] {
                                        LabeledContent("端到端同步加密密码") { Text(verbatim: value).textSelection(.enabled) }
                                    }
                                }
                            }
                        }
                        if let address = payload.searxngBaseURL, !address.isEmpty,
                           (try? WebSearchClient.validatedSearXNGEndpoint(address)) != nil {
                            DisclosureGroup("查看并确认 SearXNG 连接") {
                                Text(verbatim: address).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                Text("恢复后，本机已有或恢复的搜索令牌可能发送到此地址。")
                                    .font(.caption).foregroundStyle(.secondary)
                                Toggle("信任此搜索地址", isOn: $connections.restoreSearxng)
                            }
                        }
                    }
                }
            }
            .navigationTitle("恢复预览")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认恢复") { onRestore(selected, connections) }.disabled(selected.isEmpty)
                }
            }
        }
    }
}
