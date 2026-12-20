import Foundation
import SwiftData

/// The bookmark-ordering layout predates the reading-source flag. Both sides
/// of the inverse relationship must use the same historical message class.
enum SchemaV18: VersionedSchema {
    static let versionIdentifier = Schema.Version(18, 0, 0)
    static var models: [any PersistentModel.Type] {
        SchemaV17.models.filter {
            $0 != HistoricalStoreModels.Conversation.self && $0 != HistoricalStoreModels.ChatMessage.self
        } + [Conversation.self, ChatMessage.self]
    }

    @Model final class Conversation {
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

        init() {
            id = UUID()
            title = ""
            isPinned = false
            assistantEmoji = ""
            systemPrompt = ""
            temperature = 0
            useCustomTemperature = false
            topP = 0
            maxOutputTokens = 0
            contextMessageLimit = 0
            enableThinking = false
            thinkingBudgetTokens = 0
            isArenaMode = false
            primaryTargetData = Data()
            arenaTargetsData = Data()
            createdAt = Date()
            updatedAt = Date()
        }
    }

    @Model final class ChatMessage {
        @Attribute(.unique) var id: UUID
        var roleRaw: String
        var content: String
        var reasoningContent: String
        @Attribute(.externalStorage) var attachmentsData: Data
        var attachmentCount: Int = 0
        var isBookmarked: Bool = false
        var bookmarkSortDate: Date?
        var isContextDivider: Bool = false
        var providerID: UUID?
        var providerName: String
        var modelID: String
        var modelDisplayName: String
        var accentHex: String
        var comparisonGroupID: UUID?
        var isSelectedInGroup: Bool
        var isStreaming: Bool
        var errorMessage: String?
        var finishReason: String?
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var latencyMs: Int?
        var thinkingDurationMs: Int?
        var synthesisSourceDigest: String?
        @Attribute(.externalStorage) var assistanceMetadataData: Data?
        var parentMessageID: UUID?
        @Relationship(deleteRule: .nullify) var latestRequest: HistoricalStoreModels.RequestRecord?
        var sortIndex: Int
        var createdAt: Date
        var conversation: Conversation?

        init() {
            id = UUID()
            roleRaw = ""
            content = ""
            reasoningContent = ""
            attachmentsData = Data()
            providerName = ""
            modelID = ""
            modelDisplayName = ""
            accentHex = ""
            isSelectedInGroup = false
            isStreaming = false
            sortIndex = 0
            createdAt = Date()
        }
    }
}
