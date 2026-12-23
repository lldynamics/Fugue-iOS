import Foundation
import FugueLLM
import SwiftData
import FugueCore


// MARK: - Archive format

/// Full local backup without account credentials. Recreated providers retain their IDs for
/// conversation references and start disabled with their own local Keychain accounts.
struct BackupArchive: Codable {
    static let currentFormatVersion = 8

    var formatVersion: Int
    var exportedAt: Date
    var appVersion: String
    var providers: [ProviderBackup]
    var presets: [PresetBackup]
    var conversations: [ConversationBackup]
    var requests: [RequestRecord.Snapshot]?
    var memories: [PersonalMemory.Snapshot]?
    var books: [BookVolume.Snapshot]? = nil
    var personaProfiles: [GroupMember]? = nil
    var shelfPositions: [ShelfReadingState.Position]? = nil
    var tombstones: [SyncTombstone]? = nil
    var restorations: [SyncRestoration]? = nil
    var englishCoach: CoachPersistedState? = nil
    var annotations: [ReadingAnnotation.Snapshot]? = nil
    var workspaceDocuments: [WorkDocument]? = nil
    var standaloneProjects: [ChatProject]? = nil
    var memoryCollections: [NamedMemoryCollection]? = nil
    var friendMemories: FriendMemoryStore.PersistedState? = nil
    var blindCases: [BlindCase]? = nil
    var capabilityProbes: [CapabilityProbe.Snapshot]? = nil
    var mcpServers: [MCPServerConfig]? = nil
}

extension BackupArchive {
    /// Partial snapshots must not clear a deletion without carrying the restored entity.
    func restorationsWithContent(_ events: [SyncRestoration]) -> [SyncRestoration] {
        guard !events.isEmpty else { return [] }
        var present = Set<SyncTombstoneKey>()
        for item in conversations { present.insert(.init(kind: .conversation, id: item.id)) }
        for item in providers { present.insert(.init(kind: .provider, id: item.id)) }
        for item in presets { present.insert(.init(kind: .preset, id: item.id)) }
        for item in memories ?? [] { present.insert(.init(kind: .memory, id: item.id)) }
        for item in books ?? [] { present.insert(.init(kind: .book, id: item.id)) }
        for item in personaProfiles ?? [] { present.insert(.init(kind: .personaProfile, id: item.id)) }
        for item in annotations ?? [] { present.insert(.init(kind: .readingAnnotation, id: item.id)) }
        return events.filter { present.contains($0.key) }
    }

    /// Public exports cannot determine whether a feed path itself grants access.
    mutating func removePrivateSubscriptionURLs() {
        // MCP endpoints can carry secrets in arbitrary path segments or query strings.
        // Omit them in plaintext archives; encrypted backups retain the full configuration.
        mcpServers = nil
        func redacted(_ member: GroupMember) -> GroupMember {
            var result = member
            if var persona = result.persona {
                persona.materials = persona.materials.map { material in
                    var copy = material
                    if copy.url != nil { copy.url = nil; copy.urlRedacted = true }
                    return copy
                }
                result.persona = persona
            }
            result.persona?.feeds = (member.persona?.feeds ?? []).map {
                PersonaFeed(id: $0.id, kind: $0.kind, address: $0.kind == .blog ? "" : $0.address)
            }
            return result
        }
        personaProfiles = personaProfiles?.map(redacted)
        for index in conversations.indices {
            if var settings = conversations[index].assistanceSettings {
                settings.groupMembers = settings.groupMembers.map(redacted)
                settings.privatePersona = settings.privatePersona.map(redacted)
                conversations[index].assistanceSettings = settings
            }
            for mi in conversations[index].messages.indices {
                guard var notice = conversations[index].messages[mi].assistanceMetadata?.sourceNotice else { continue }
                notice.title = notice.publicTitle
                var origin = URLComponents()
                origin.scheme = "https"
                origin.host = notice.url.host
                guard let host = origin.host, !host.isEmpty, let url = origin.url else {
                    conversations[index].messages[mi].content = notice.excerptBody
                    conversations[index].messages[mi].assistanceMetadata?.sourceNotice = nil
                    continue
                }
                notice.url = url
                conversations[index].messages[mi].content = notice.excerptBody
                conversations[index].messages[mi].assistanceMetadata?.sourceNotice = notice
            }
        }
    }
}

struct ProviderBackup: Codable {
    var id: UUID
    var name: String
    var protocolRaw: String
    var baseURL: String
    var iconSymbol: String
    var accentHex: String
    var isEnabled: Bool
    var sortOrder: Int
    var models: [ModelSpec]
    /// Secret headers are exported with an empty value (the value lives in the Keychain).
    var customHeaders: [CustomHeader]
    var notes: String
    var updatedAt: Date? = nil
}

struct PresetBackup: Codable, Equatable {
    var id: UUID
    var name: String
    var iconEmoji: String
    var subtitle: String
    var systemPrompt: String
    var temperature: Double
    var useCustomTemperature: Bool
    var topP: Double
    var maxOutputTokens: Int
    var contextMessageLimit: Int
    var enableThinking: Bool
    var thinkingBudgetTokens: Int
    var isBuiltIn: Bool
    var sortOrder: Int
    var knowledgeVolumeIDs: [UUID]? = nil
    var memoryIDs: [UUID]? = nil
}

struct ConversationBackup: Codable {
    var id: UUID
    var title: String
    var isPinned: Bool
    var assistantID: UUID?
    var assistantEmoji: String
    var systemPrompt: String
    var temperature: Double
    var useCustomTemperature: Bool
    var topP: Double
    var maxOutputTokens: Int
    var contextMessageLimit: Int
    var enableThinking: Bool
    var thinkingBudgetTokens: Int
    var isArenaMode: Bool
    var primaryTarget: ResolvedModelTarget?
    var arenaTargets: [ResolvedModelTarget]
    var assistanceSettings: AssistanceSettings?
    var activeLeafMessageID: UUID?
    var folderTag: String?
    var createdAt: Date
    var updatedAt: Date
    var messages: [MessageBackup]
    var organizationEdits: ConversationOrganizationEdits?
    var legacyImportID: UUID?
    var messageChanges: [UUID: MessagePresenceChange]? = nil

    mutating func resolveLinkedPersonas(_ profiles: [UUID: GroupMember]) {
        guard !profiles.isEmpty, var settings = assistanceSettings else { return }
        for i in settings.groupMembers.indices {
            let member = settings.groupMembers[i]
            if let id = member.profileID, let current = profiles[id] {
                settings.groupMembers[i] = current.inRoom(replacing: member)
            }
        }
        if let old = settings.privatePersona, let id = old.profileID, let current = profiles[id] {
            settings.privatePersona = current
            if primaryTarget?.id == old.target.id { primaryTarget = current.target }
            if title == old.name { title = current.name }
            assistantEmoji = current.avatarEmoji
        }
        assistanceSettings = settings
    }

    mutating func preserveLocalRecipients(from local: ConversationBackup) {
        // The context limit controls how much local history a future send exposes.
        contextMessageLimit = local.contextMessageLimit
        isArenaMode = local.isArenaMode
        primaryTarget = local.primaryTarget
        arenaTargets = local.arenaTargets
        guard let localSettings = local.assistanceSettings, var settings = assistanceSettings else {
            assistanceSettings = local.assistanceSettings
            return
        }
        settings.usePersonalMemory = localSettings.usePersonalMemory
        settings.scopedMemoryIDs = localSettings.scopedMemoryIDs
        settings.enableAgentTools = localSettings.enableAgentTools
        settings.enableNativeGrounding = localSettings.enableNativeGrounding
        settings.voicePractice = localSettings.voicePractice
        settings.knowledgeVolumeIDs = localSettings.knowledgeVolumeIDs
        settings.companionBookID = localSettings.companionBookID
        settings.bookFriend = localSettings.bookFriend
        settings.automaticRouting = localSettings.automaticRouting
        settings.imageTarget = localSettings.imageTarget
        settings.codeTarget = localSettings.codeTarget
        settings.fallbackEnabled = localSettings.fallbackEnabled
        settings.fallbackTargets = localSettings.fallbackTargets
        settings.autoGenerateTitle = localSettings.autoGenerateTitle
        settings.isGroupMode = localSettings.isGroupMode
        let importedMembers = settings.groupMembers
        let localMembers = localSettings.groupMembers
        settings.groupMembers = localMembers.map { member in
            guard var imported = importedMembers.first(where: {
                $0.id == member.id && $0.target.id == member.target.id && $0.isMuted == member.isMuted &&
                    $0.profileID == member.profileID
            }) else { return member }
            imported.target = member.target
            imported.bookFriend = member.bookFriend
            return imported.preservingRedactedFeedAddresses(from: member)
        }
        let approvedTargets = Dictionary(localMembers.filter { !$0.isMuted }.map { ($0.target.id, $0.target) },
                                         uniquingKeysWith: { first, _ in first })
        var memberIDs = Set(localMembers.map(\.id))
        for var member in importedMembers where memberIDs.insert(member.id).inserted {
            guard settings.groupMembers.count < 6 else { break }
            if let target = approvedTargets[member.target.id] {
                member.target = target
            } else {
                member.isMuted = true
            }
            member.bookFriend = nil
            settings.groupMembers.append(member)
        }
        settings.privatePersona = localSettings.privatePersona
        assistanceSettings = settings
    }

    // Hash only portable configuration. Activity, organization, device cursors and history
    // have independent merge rules and must never make a settings edit appear newer.
    func configurationDigest(legacy: Bool = false) throws -> UUID {
        var config = self
        config.messages = []
        config.title = ""
        config.folderTag = nil
        config.isPinned = false
        config.activeLeafMessageID = nil
        config.createdAt = .distantPast
        config.updatedAt = .distantPast
        config.assistanceSettings = (assistanceSettings ?? AssistanceSettings()).forPersonaBackup
        config.assistanceSettings?.studyCheckpoint = nil
        config.assistanceSettings?.stageSummaries = nil
        if !legacy {
            // Only include settings that incoming configurations can actually change.
            // Locally chosen recipients and independent project revisions must not
            // turn into conflicts when a second device edits the system prompt.
            config.contextMessageLimit = 0
            config.isArenaMode = false
            config.primaryTarget = nil
            config.arenaTargets = []
            let source = config.assistanceSettings ?? AssistanceSettings()
            var portable = AssistanceSettings(enablePromptCaching: source.enablePromptCaching,
                groupMembers: source.groupMembers, groupSpeakingMode: source.groupSpeakingMode,
                groupSpeechStyle: source.groupSpeechStyle, groupMaxRelayTurns: source.groupMaxRelayTurns,
                groupSplitShortBubbles: source.groupSplitShortBubbles)
            portable.linkedFriendName = source.linkedFriendName
            portable.fallbackOnExtendedErrors = source.fallbackOnExtendedErrors
            config.assistanceSettings = portable
        }
        config.legacyImportID = nil
        config.organizationEdits = nil
        config.messageChanges = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return UUID(contentOf: try encoder.encode(config))
    }

    var organization: ImportedOrganization {
        ImportedOrganization(title: title, isPinned: isPinned, folderTag: folderTag)
    }
}

struct MessageBackup: Codable {
    var id: UUID
    var role: String
    var content: String
    var reasoningContent: String
    var attachments: [MessageAttachment]
    var providerID: UUID?
    var providerName: String
    var modelID: String
    var modelDisplayName: String
    var accentHex: String
    var comparisonGroupID: UUID?
    var isSelectedInGroup: Bool
    var errorMessage: String?
    var finishReason: String?
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var latencyMs: Int?
    var thinkingDurationMs: Int?
    var synthesisSourceDigest: String?
    var latestRequestID: UUID?
    var assistanceMetadata: AssistanceMetadata?
    var parentMessageID: UUID?
    var sortIndex: Int
    var createdAt: Date
}

/// The text-only export written by earlier versions (a bare array of conversations).
struct LegacyExportConversation: Codable {
    struct Message: Codable {
        let role: String
        let model: String
        let provider: String
        let reasoning: String
        let content: String
        let createdAt: Date
    }

    let title: String
    let systemPrompt: String
    let updatedAt: Date
    let messages: [Message]

    func matches(_ chat: Conversation) -> Bool {
        guard chat.title == title, chat.systemPrompt == systemPrompt, chat.messages.count == messages.count,
              chat.createdAt == (messages.first?.createdAt ?? updatedAt) else { return false }
        return zip(messages, chat.sortedMessages).allSatisfy { old, local in
            local.role == (MessageRole(rawValue: old.role) ?? .user) && local.content == old.content &&
            local.reasoningContent == old.reasoning && local.createdAt == old.createdAt &&
            local.modelID == old.model && local.providerName == old.provider
        }
    }

}

enum BackupError: LocalizedError {
    case credentialsUnavailable
    case snapshotChanged
    case storageUnavailable
    case conflictingIDs
    case unrecognizedFormat
    case newerFormat(Int)
    case fileTooLarge
    case conversationMessageLimit
    case personalMemoryLimit

    var errorDescription: String? {
        switch self {
        case .credentialsUnavailable: return String(localized: "无法完整读取备份凭据，请解锁设备后重试。")
        case .snapshotChanged: return String(localized: "备份期间数据持续变化，请稍后重试。")
        case .storageUnavailable:
            return String(localized: "请等本地数据库恢复后再备份或导入。")
        case .conflictingIDs:
            return String(localized: "备份包含冲突的标识，未导入任何数据。")
        case .unrecognizedFormat:
            return String(localized: "无法识别该文件，请选择由「夜奔」导出的备份（.fuguebackup 或旧版 JSON）。")
        case .newerFormat(let version):
            return String(localized: "该备份来自更新版本的「夜奔」（格式 v\(version)），请先升级 App 再导入。")
        case .fileTooLarge:
            return String(localized: "备份文件超过 256 MiB 上限。")
        case .conversationMessageLimit:
            return String(localized: "单个对话超过 50,000 条消息的导入上限。")
        case .personalMemoryLimit:
            return String(localized: "备份合并后的个人记忆超过 600 条上限，未导入任何数据。")
        }
    }
}

struct ImportSummary: Equatable, Sendable {
    var providers = 0
    var presets = 0
    var conversations = 0
    var messages = 0
    var restoredConversations = 0
    var requests = 0
    var memories = 0
    var books = 0
    var deleted = 0
    /// Items already present (same ID) and therefore left untouched.
    var skipped = 0
    var credentialConflicts: [String] = []
    var keptLocalProfileChanges = false
    var profileConflictCopies = 0
    var confirmedCredentials = 0
    var failedCredentialWrites = 0
    var restoredProfiles = 0
    var originalPDFWriteFailed = false
    var knowledgeRestoreFailed = false
    var workspaceItems = 0
    var memoryCollections = 0
    var memoryCollectionWriteFailed = false
    var englishCoachWriteFailed = false
    var friendMemoryWriteFailed = false
    var annotations = 0
    var drafts = 0
    var conflictingDrafts = 0
    var draftFailures = 0

    var hasWarnings: Bool {
        originalPDFWriteFailed || !credentialConflicts.isEmpty || failedCredentialWrites > 0 || knowledgeRestoreFailed || memoryCollectionWriteFailed ||
            englishCoachWriteFailed || friendMemoryWriteFailed || draftFailures > 0
    }
    var title: String {
        if profileConflictCopies > 0 { return String(localized: "已保留 \(profileConflictCopies) 份同步冲突副本") }
        return hasWarnings ? String(localized: "备份需继续处理") : String(localized: "导入完成")
    }

    var description: String {
        var parts: [String] = []
        if restoredProfiles > 0 { parts.append(String(localized: "人物档案 \(restoredProfiles) 个")) }
        if workspaceItems > 0 { parts.append(String(localized: "工作区内容 \(workspaceItems) 项")) }
        if memoryCollections > 0 { parts.append(String(localized: "记忆集合 \(memoryCollections) 个")) }
        if annotations > 0 { parts.append(String(localized: "读书摘录 \(annotations) 条")) }
        if drafts > 0 { parts.append(String(localized: "未发送草稿 \(drafts) 份")) }
        if conflictingDrafts > 0 { parts.append(String(localized: "\(conflictingDrafts) 份不同版本已另存至「找回的草稿」分组")) }
        if draftFailures > 0 { parts.append(String(localized: "有 \(draftFailures) 份草稿未能写入，可以重新导入")) }
        if restoredConversations > 0 {
            parts.append(String(localized: "已恢复 \(restoredConversations) 个原对话"))
        }
        if conversations > 0 { parts.append(String(localized: "新建对话 \(conversations) 个")) }
        if messages > 0 { parts.append(String(localized: "消息 \(messages) 条")) }
        if providers > 0 { parts.append(String(localized: "服务商 \(providers) 个")) }
        if presets > 0 { parts.append(String(localized: "助手 \(presets) 个")) }
        if requests > 0 { parts.append(String(localized: "请求记录 \(requests) 条")) }
        if books > 0 { parts.append(String(localized: "书籍 \(books) 本")) }
        if memories > 0 {
            parts.append(String(localized: "记忆 \(memories) 条"))
        }
        if deleted > 0 {
            parts.append(String(localized: "同步移除 \(deleted) 项"))
        }
        if skipped > 0 {
            parts.append(String(localized: "跳过已存在的 \(skipped) 项"))
        }
        var lines: [String] = []
        if !parts.isEmpty {
            let list = parts.joined(separator: String(localized: "，"))
            lines.append(String(localized: "已导入：\(list)。"))
        }
        if originalPDFWriteFailed { lines.append(String(localized: "原版 PDF 未能写入，可重新导入备份。")) }
        if memoryCollectionWriteFailed { lines.append(String(localized: "记忆集合未能写入，可重新导入备份。")) }
        if englishCoachWriteFailed { lines.append(String(localized: "英语学习资料未能写入，可重新导入备份。")) }
        if friendMemoryWriteFailed { lines.append(String(localized: "好友记忆未能写入，可重新导入备份。")) }
        if providers > 0 {
            lines.append(String(localized: "请在服务商设置中核对导入的连接地址，再启用服务商。"))
        }
        if confirmedCredentials > 0 {
            lines.append(String(localized: "已确认 \(confirmedCredentials) 项凭据保存在钥匙串中。"))
        }
        if !credentialConflicts.isEmpty {
            let names = credentialConflicts.joined(separator: String(localized: "，"))
            lines.append(String(localized: "以下服务商的连接或请求头与备份不一致，请在服务商设置中核对并重新填写凭据：\(names)。"))
        }
        if failedCredentialWrites > 0 {
            lines.append(String(localized: "有 \(failedCredentialWrites) 项凭据未能存入钥匙串。请解锁设备后重新导入此备份。"))
        }
        if knowledgeRestoreFailed {
            lines.append(String(localized: "助手知识库绑定未能保存。请在助手编辑页检查绑定文件和设备空间，然后重新导入此备份。"))
        }
        return lines.isEmpty ? String(localized: "备份中没有需要导入的内容。") : lines.joined(separator: "\n")
    }
}
