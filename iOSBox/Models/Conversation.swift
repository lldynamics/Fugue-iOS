import Foundation
import SwiftData

struct ImportedOrganization: Codable, Equatable {
    var title: String
    var isPinned: Bool
    var folderTag: String?
}

enum LinkedConversationFriend {
    static func normalizedName(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(80))
    }
}

struct ImportedSettingsVersion: Codable, Equatable {
    let digest: UUID
    let exportedAt: Date
}

struct ConversationOrganizationEdits: Codable, Equatable {
    var title: TimeInterval?
    var pin: TimeInterval?
    var tag: TimeInterval?
}

struct ConversationBackupState: Codable, Equatable {
    var lastImportedOrganization: ImportedOrganization?
    var lastImportedSettings: ImportedSettingsVersion?
    var legacyImportID: UUID?
    var organizationEdits: ConversationOrganizationEdits?
    var messageChanges: [UUID: MessagePresenceChange]?
}

struct MessagePresenceChange: Codable, Equatable {
    var time: TimeInterval
    var deleted: Bool

    static func record(_ ids: [UUID], deleted: Bool, in changes: inout [UUID: Self]) {
        let now = Date().timeIntervalSince1970
        for id in ids {
            let previous = changes[id]?.time ?? 0
            changes[id] = Self(time: max(now, previous.nextUp), deleted: deleted)
        }
    }

    static func recordDeletion(_ ids: [UUID], in conversation: Conversation) {
        guard !ids.isEmpty else { return }
        var changes = conversation.backupState.messageChanges ?? [:]
        record(ids, deleted: true, in: &changes)
        conversation.backupState.messageChanges = changes
    }

    func supersedes(_ other: Self?) -> Bool {
        guard let other else { return true }
        return time > other.time || (time == other.time && deleted && !other.deleted)
    }
}

// Keep the original settings keys at the top level for old databases and older app versions.
private struct StoredConversationSettings: Codable {
    var settings = AssistanceSettings()
    var backupState = ConversationBackupState()

    private enum CodingKeys: String, CodingKey { case backupState }
    init() {}
    init(from decoder: Decoder) throws {
        settings = try AssistanceSettings(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        backupState = try container.decodeIfPresent(ConversationBackupState.self, forKey: .backupState) ?? .init()
    }
    func encode(to encoder: Encoder) throws {
        try settings.encode(to: encoder)
        if backupState != .init() {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(backupState, forKey: .backupState)
        }
    }
}

@Model
final class Conversation {
    #Index<Conversation>([\.updatedAt], [\.isPinned, \.updatedAt])

    @Attribute(.unique) var id: UUID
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
    var primaryTargetData: Data
    var arenaTargetsData: Data
    @Attribute(.externalStorage) var assistanceSettingsData: Data?
    var activeLeafMessageID: UUID?
    var folderTag: String?
    var createdAt: Date
    var updatedAt: Date
    var lastMessagePreview: String = ""
    var lastMessageRoleRaw: String? = nil
    var messageCount: Int = 0
    var bookmarkedCount: Int = 0
    var attachmentCount: Int = 0
    var modeRaw: String = "single"

    @Relationship(deleteRule: .cascade, inverse: \ChatMessage.conversation)
    var messages: [ChatMessage] = []

    @Transient private var cachedSettingsSource: Data?
    @Transient private var cachedSettingsDecoded: StoredConversationSettings?
    @Transient private var cachedPrimarySource: Data?
    @Transient private var cachedPrimaryDecoded: ResolvedModelTarget??
    @Transient private var cachedArenaSource: Data?
    @Transient private var cachedArenaDecoded: [ResolvedModelTarget]?
    @Transient private var linearSummarySourceCount: Int?
    @Transient private var appendedSummaryReplyID: UUID?
    @Transient private(set) var toolAuthorizationEpoch: UInt64 = 0
    @Transient private(set) var fallbackAuthorizationEpoch: UInt64 = 0
    @Transient private(set) var nativeSearchAuthorizationEpoch: UInt64 = 0
    @MainActor var hasPersonalMemoryOptions: Bool {
        assistanceSettings.usePersonalMemory || AppPreferences.shared.automaticPersonalMemory
    }

    @Transient private(set) var memoryAuthorizationEpoch: UInt64 = 0

    /// Localized placeholder title; replaced by the first message once the user sends one.
    static var defaultTitle: String { String(localized: "新对话") }

    /// True for the placeholder title in any language the app has run in.
    static func isDefaultTitle(_ title: String) -> Bool {
        title == defaultTitle || title == "新对话" || title == "New Chat"
    }

    init(
        id: UUID = UUID(),
        title: String = Conversation.defaultTitle,
        isPinned: Bool = false,
        assistantID: UUID? = nil,
        assistantEmoji: String = "✨",
        systemPrompt: String = "",
        temperature: Double = 0.7,
        useCustomTemperature: Bool = true,
        topP: Double = 1.0,
        maxOutputTokens: Int = 0,
        contextMessageLimit: Int = 20,
        enableThinking: Bool = true,
        thinkingBudgetTokens: Int = 4096,
        isArenaMode: Bool = false,
        primaryTarget: ResolvedModelTarget? = nil,
        arenaTargets: [ResolvedModelTarget] = []
    ) {
        self.id = id
        self.title = title
        self.isPinned = isPinned
        self.assistantID = assistantID
        self.assistantEmoji = assistantEmoji
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.useCustomTemperature = useCustomTemperature
        self.topP = topP
        self.maxOutputTokens = maxOutputTokens
        self.contextMessageLimit = contextMessageLimit
        self.enableThinking = enableThinking
        self.thinkingBudgetTokens = thinkingBudgetTokens
        self.isArenaMode = isArenaMode
        self.primaryTargetData = (try? JSONEncoder().encode(primaryTarget)) ?? Data()
        self.arenaTargetsData = (try? JSONEncoder().encode(arenaTargets)) ?? Data()
        self.createdAt = Date()
        self.updatedAt = Date()
        self.lastMessagePreview = ""
        self.lastMessageRoleRaw = nil
        self.messageCount = 0
        self.bookmarkedCount = 0
        self.attachmentCount = 0
        self.modeRaw = isArenaMode ? "arena" : "single"
    }

    private var storedSettings: StoredConversationSettings {
        get {
            guard let raw = assistanceSettingsData, !raw.isEmpty else {
                return StoredConversationSettings()
            }
            if let cached = cachedSettingsDecoded, cachedSettingsSource == raw {
                return cached
            }
            let decoded = (try? JSONDecoder().decode(StoredConversationSettings.self, from: raw)) ?? StoredConversationSettings()
            cachedSettingsSource = raw
            cachedSettingsDecoded = decoded
            return decoded
        }
        set {
            let encoded = try? JSONEncoder().encode(newValue)
            assistanceSettingsData = encoded
            cachedSettingsSource = encoded
            cachedSettingsDecoded = newValue
        }
    }

    var assistanceSettings: AssistanceSettings {
        get { storedSettings.settings }
        set {
            let old = storedSettings.settings
            if old.enableAgentTools && !newValue.enableAgentTools {
                toolAuthorizationEpoch &+= 1
            }
            if old.fallbackEnabled != newValue.fallbackEnabled || old.fallbackTargets != newValue.fallbackTargets
                || old.fallbackOnExtendedErrors != newValue.fallbackOnExtendedErrors {
                fallbackAuthorizationEpoch &+= 1
            }
            if old.enableNativeGrounding != newValue.enableNativeGrounding {
                nativeSearchAuthorizationEpoch &+= 1
            }
            if old.usePersonalMemory != newValue.usePersonalMemory || old.scopedMemoryIDs != newValue.scopedMemoryIDs {
                memoryAuthorizationEpoch &+= 1
            }
            storedSettings.settings = newValue
            updateMode(using: newValue)
        }
    }

    private func updateMode(using settings: AssistanceSettings) {
        let mode = settings.studyCheckpoint != nil ? "study" : (settings.isGroupMode ? "group" : (isArenaMode ? "arena" : "single"))
        if modeRaw != mode { modeRaw = mode }
    }

    var canLinkAsFriend: Bool {
        !isArenaMode && !isGroupMode && activeBookFriend == nil && assistanceSettings.privatePersona == nil
    }

    var linkedFriendName: String? {
        canLinkAsFriend ? assistanceSettings.linkedFriendName : nil
    }

    /// Directory metadata only; this never copies messages or changes consent.
    func setLinkedFriendName(_ name: String?) {
        guard name == nil || canLinkAsFriend else { return }
        assistanceSettings.linkedFriendName = LinkedConversationFriend.normalizedName(name)
    }

    var backupState: ConversationBackupState {
        get { storedSettings.backupState }
        set { storedSettings.backupState = newValue }
    }

    func rename(to value: String) {
        guard title != value else { return }
        title = value
        recordOrganizationEdit(\.title)
    }

    func setPinned(_ value: Bool) {
        guard isPinned != value else { return }
        isPinned = value
        recordOrganizationEdit(\.pin)
    }

    func setFolderTag(_ value: String?) {
        guard folderTag != value else { return }
        folderTag = value
        recordOrganizationEdit(\.tag)
    }

    private func recordOrganizationEdit(_ field: WritableKeyPath<ConversationOrganizationEdits, TimeInterval?>) {
        var edits = backupState.organizationEdits ?? .init()
        edits[keyPath: field] = Date().timeIntervalSince1970
        backupState.organizationEdits = edits
        if let modelContext {
            if field == \.tag {
                SearchIndexer.shared.markConversationDirty(id, in: modelContext.container)
            } else {
                SearchIndexer.shared.markMessagesChanged([], conversationID: id, in: modelContext.container)
            }
        }
    }

    var readingVolumeID: UUID? {
        guard !isArenaMode, !isGroupMode else { return nil }
        return activeBookFriend?.bookID ?? assistanceSettings.knowledgeVolumeIDs.first
    }

    var activeBookFriend: BookFriend? {
        let settings = assistanceSettings
        return !isArenaMode && !settings.isGroupMode ? settings.bookFriend : nil
    }

    /// A shared knowledge document obeys the tightest reading boundary for that book in this chat.
    var readingChapterLimits: [UUID: Int] {
        let friends = isGroupMode ? groupMembers.compactMap(\.bookFriend) : [activeBookFriend].compactMap { $0 }
        var limits: [UUID: Int] = [:]
        for friend in friends {
            if let end = friend.throughChapter {
                let limit = (0..<BookManuscript.maximumChapters).contains(end) ? end : -1
                limits[friend.bookID] = min(limits[friend.bookID] ?? limit, limit)
            }
        }
        return limits
    }

    var isGroupMode: Bool {
        get { assistanceSettings.isGroupMode }
        set {
            var s = assistanceSettings
            s.isGroupMode = newValue
            assistanceSettings = s
            if newValue {
                isArenaMode = false
            }
        }
    }

    var groupMembers: [GroupMember] {
        get {
            var seen = Set<UUID>()
            return assistanceSettings.groupMembers.filter { seen.insert($0.id).inserted }
        }
        set {
            var s = assistanceSettings
            s.groupMembers = newValue
            assistanceSettings = s
        }
    }

    var activeGroupMembers: [GroupMember] {
        groupMembers.filter { !$0.isMuted }
    }

    var primaryTarget: ResolvedModelTarget? {
        get {
            let raw = primaryTargetData
            guard !raw.isEmpty else { return nil }
            if let cached = cachedPrimaryDecoded, cachedPrimarySource == raw {
                return cached
            }
            let decoded = try? JSONDecoder().decode(ResolvedModelTarget.self, from: raw)
            cachedPrimarySource = raw
            cachedPrimaryDecoded = decoded
            return decoded
        }
        set {
            let encoded = (try? JSONEncoder().encode(newValue)) ?? Data()
            primaryTargetData = encoded
            cachedPrimarySource = encoded
            cachedPrimaryDecoded = newValue
        }
    }

    var arenaTargets: [ResolvedModelTarget] {
        get {
            let raw = arenaTargetsData
            guard !raw.isEmpty else { return [] }
            if let cached = cachedArenaDecoded, cachedArenaSource == raw {
                return cached
            }
            let decoded = (try? JSONDecoder().decode([ResolvedModelTarget].self, from: raw)) ?? []
            cachedArenaSource = raw
            cachedArenaDecoded = decoded
            return decoded
        }
        set {
            let encoded = (try? JSONEncoder().encode(newValue)) ?? Data()
            arenaTargetsData = encoded
            cachedArenaSource = encoded
            cachedArenaDecoded = newValue
        }
    }

    /// Refresh an unsent chat's selection within its chosen API account. Sent messages retain their model snapshots.
    func updateDraftModel(from available: [ResolvedModelTarget], replacingLegacy legacyIDs: Set<String> = [],
                          preservingUnavailableProviders providerIDs: Set<UUID> = []) {
        guard messages.isEmpty, !isGroupMode else { return }
        if isArenaMode {
            let saved = arenaTargets
            let selectedIDs = Set(saved.map(\.id))
            var replacements = available.filter { !selectedIDs.contains($0.id) }
            let current = saved.compactMap { target -> ResolvedModelTarget? in
                if let live = available.first(where: { $0.id == target.id }) { return live }
                if providerIDs.contains(target.providerID) { return target }
                guard legacyIDs.contains(target.id),
                      let index = replacements.firstIndex(where: { $0.providerID == target.providerID }) else { return nil }
                return replacements.remove(at: index)
            }
            if current != saved { arenaTargets = current }
            return
        }
        guard let selected = primaryTarget else { return }
        let current = available.first { $0.id == selected.id }
        if current == nil && providerIDs.contains(selected.providerID) { return }
        let next = current ?? (legacyIDs.contains(selected.id) ? available.first { $0.providerID == selected.providerID } : nil)
        if selected != next { primaryTarget = next }
    }

    var sortedMessages: [ChatMessage] {
        // Read SwiftData sort keys once per row, including when the relationship is faulted.
        var rows = messages.map { (message: $0, date: $0.createdAt, order: $0.sortIndex) }
        rows.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.order < rhs.order }
            return lhs.date < rhs.date
        }
        return rows.map { $0.message }
    }

    func normalizeMessageOrderIfNeeded() {
        guard messages.contains(where: { !(0...Int(Int32.max)).contains($0.sortIndex) }) else { return }
        for (index, message) in sortedMessages.enumerated() {
            message.sortIndex = index
        }
    }

    func nextMessageSortIndex() -> Int {
        normalizeMessageOrderIfNeeded()
        return (sortedMessages.last?.sortIndex ?? 0) + 1
    }

    func recomputeSummary() {
        appendedSummaryReplyID = nil
        linearSummarySourceCount = messages.count
        let active = ConversationTree.usesTree(self) ? ConversationTree.activeMessages(in: self) : sortedMessages
        let eligible = active.filter { !$0.isContextDivider }
        messageCount = eligible.count
        var bookmarks = 0
        var attachments = 0
        for msg in messages {
            if msg.isBookmarked || msg.assistanceMetadata.isBookmarked {
                bookmarks += 1
            }
            attachments += msg.attachmentCount > 0 ? msg.attachmentCount : msg.attachments.count
        }
        bookmarkedCount = bookmarks
        attachmentCount = attachments
        updateMode(using: assistanceSettings)
        updateSummaryPreview(eligible.last(where: Self.hasPreview) ?? eligible.last)
    }

    /// The normal send path creates exactly one user message and one empty reply.
    /// A count mismatch (for example a legacy store) takes the full reconciliation path.
    func summarizeLinearAppend(user: ChatMessage, reply: ChatMessage, previousCount: Int) -> Bool {
        guard (linearSummarySourceCount ?? messageCount) == previousCount else { return false }
        linearSummarySourceCount = previousCount + 2
        appendedSummaryReplyID = reply.id
        messageCount += 2
        attachmentCount += user.attachmentCount
        updateMode(using: assistanceSettings)
        updateSummaryPreview(user)
        return true
    }

    func finishLinearAppend(reply: ChatMessage) -> Bool {
        guard appendedSummaryReplyID == reply.id, reply.conversation?.id == id,
              activeLeafMessageID == nil, !isArenaMode, !isGroupMode else { return false }
        appendedSummaryReplyID = nil
        attachmentCount += reply.attachmentCount
        if Self.hasPreview(reply) { updateSummaryPreview(reply) }
        return true
    }

    private static func hasPreview(_ message: ChatMessage) -> Bool {
        !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || message.attachmentCount > 0 || !message.attachments.isEmpty
    }

    private func updateSummaryPreview(_ tail: ChatMessage?) {
        if let tail {
            lastMessageRoleRaw = tail.roleRaw
            let line = tail.content
                .split(whereSeparator: \.isNewline)
                .lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? ""
            if !line.isEmpty {
                let speaker = tail.assistanceMetadataData != nil ? tail.assistanceMetadata.groupMemberName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                let text = (speaker.map { !$0.isEmpty } == true) ? "\(speaker!)：\(line)" : line
                lastMessagePreview = String(text.prefix(160))
            } else if tail.attachmentCount > 0 || !tail.attachments.isEmpty {
                let count = max(tail.attachmentCount, tail.attachments.count)
                let label = count == 1 ? String(localized: "1 个附件") : String(localized: "\(count) 个附件")
                let speaker = tail.assistanceMetadataData != nil ? tail.assistanceMetadata.groupMemberName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                let text = (speaker.map { !$0.isEmpty } == true) ? "\(speaker!)：\(label)" : label
                lastMessagePreview = String(text.prefix(160))
            } else {
                lastMessagePreview = ""
            }
        } else {
            lastMessageRoleRaw = nil
            lastMessagePreview = ""
        }
    }

    func applyPreset(_ preset: AssistantPreset) {
        assistantID = preset.id
        if !isGroupMode {
            assistantEmoji = preset.iconEmoji
            systemPrompt = preset.systemPrompt
            temperature = preset.temperature
            useCustomTemperature = preset.useCustomTemperature
        }
        topP = preset.topP
        maxOutputTokens = preset.maxOutputTokens
        contextMessageLimit = preset.contextMessageLimit
        enableThinking = preset.enableThinking
        thinkingBudgetTokens = preset.thinkingBudgetTokens
        // Applying a preset scopes memory; the conversation still controls whether memory is sent.
        if let bindings = try? PresetKnowledgeStore.shared.readableBindings() {
            assistanceSettings.scopedMemoryIDs = bindings[PresetKnowledgeStore.memoryKey(preset.id)].map(Set.init)
        } else {
            assistanceSettings.scopedMemoryIDs = []
        }
        let boundVolumes = preset.knowledgeVolumeIDs
        if !boundVolumes.isEmpty {
            var s = assistanceSettings
            s.knowledgeVolumeIDs = boundVolumes
            assistanceSettings = s
        }
    }
}
