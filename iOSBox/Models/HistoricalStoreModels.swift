import Foundation
import SwiftData

/// Stored properties from the V13 release (941b499) and the deletion outboxes introduced
/// with the V14–V16 schema ladder (bc1532a). Constructors do not set schema defaults.
enum HistoricalStoreModels {
    /// V17 introduced independent workspace documents and projects.
    @Model final class WorkspaceRecord {
        @Attribute(.unique) var id: UUID
        var kind: String
        var data: Data
        var updated: Date

        init(id: UUID = UUID(), kind: String = "document", data: Data = Data()) {
            self.id = id
            self.kind = kind
            self.data = data
            updated = .now
        }
    }

    @Model final class ProviderConfig {
        @Attribute(.unique) var id: UUID
        var name: String
        var protocolRaw: String
        var baseURL: String
        var iconSymbol: String
        var accentHex: String
        var isEnabled: Bool
        var sortOrder: Int
        var modelsData: Data
        var headersData: Data
        var notes: String
        var createdAt: Date
        var updatedAt: Date
        private var restoredCredentialID: UUID?
        private var connectionCredentialID: UUID?

        init() {
            id = UUID()
            name = ""
            protocolRaw = ""
            baseURL = ""
            iconSymbol = ""
            accentHex = ""
            isEnabled = false
            sortOrder = 0
            modelsData = Data()
            headersData = Data()
            notes = ""
            createdAt = Date()
            updatedAt = Date()
        }
    }

    @Model final class AssistantPreset {
        @Attribute(.unique) var id: UUID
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
        var createdAt: Date

        init() {
            id = UUID()
            name = ""
            iconEmoji = ""
            subtitle = ""
            systemPrompt = ""
            temperature = 0
            useCustomTemperature = false
            topP = 0
            maxOutputTokens = 0
            contextMessageLimit = 0
            enableThinking = false
            thinkingBudgetTokens = 0
            isBuiltIn = false
            sortOrder = 0
            createdAt = Date()
        }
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
        @Relationship(deleteRule: .nullify) var latestRequest: RequestRecord?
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

    @Model final class RequestRecord {
        @Attribute(.unique) var id: UUID
        var operationID: UUID
        var attempt: Int
        var conversationID: UUID
        var messageID: UUID
        var providerID: UUID
        var providerName: String
        var modelID: String
        var modelDisplayName: String
        var protocolRaw: String
        var kindRaw: String
        var statusRaw: String
        var startedAt: Date
        var endedAt: Date?
        var firstReasoningMs: Int?
        var firstContentMs: Int?
        var lastOutputMs: Int?
        var durationMs: Int?
        var outputChunkCount: Int
        var isStreamed: Bool
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var cacheWriteTokens: Int?
        var httpStatus: Int?
        var inputPricePerMillion: Double?
        var outputPricePerMillion: Double?
        var currency: String?

        init() {
            id = UUID()
            operationID = UUID()
            attempt = 0
            conversationID = UUID()
            messageID = UUID()
            providerID = UUID()
            providerName = ""
            modelID = ""
            modelDisplayName = ""
            protocolRaw = ""
            kindRaw = ""
            statusRaw = ""
            startedAt = Date()
            outputChunkCount = 0
            isStreamed = false
        }
    }

    @Model final class PersonalMemory {
        @Attribute(.unique) var id: UUID
        var content: String
        var isEnabled: Bool
        var createdAt: Date
        var updatedTimestamp: Double?

        init() {
            id = UUID()
            content = ""
            isEnabled = false
            createdAt = Date()
        }
    }

    @Model final class BookVolume {
        @Attribute(.unique) var id: UUID
        var title: String
        var chapterTitles: [String]
        var importedAt: Date
        var manuscriptByteCount: Int?
        @Attribute(.externalStorage) var chapterManifestData: Data?

        init() {
            id = UUID()
            title = ""
            chapterTitles = []
            importedAt = Date()
        }
    }

    @Model final class PersonaProfile {
        @Attribute(.unique) var id: UUID
        var name: String
        @Attribute(.externalStorage) var memberData: Data

        init() {
            id = UUID()
            name = ""
            memberData = Data()
        }
    }

    @Model final class ShelfReadingState {
        @Attribute(.unique) var bookID: UUID
        var conversationID: UUID?
        var chapter: Int
        var paragraph: Int
        var updatedTimestamp: Double?

        init() {
            bookID = UUID()
            chapter = 0
            paragraph = 0
        }
    }

    @Model final class ReadingAnnotation {
        @Attribute(.unique) var id: UUID
        var volumeID: UUID
        var bookTitle: String
        var chapterTitle: String
        var chapterIndex: Int
        var utf16Offset: Int
        var excerpt: String
        var note: String
        var updatedAt: Date

        init() {
            id = UUID()
            volumeID = UUID()
            bookTitle = ""
            chapterTitle = ""
            chapterIndex = 0
            utf16Offset = 0
            excerpt = ""
            note = ""
            updatedAt = Date()
        }
    }

    @Model final class PracticeMeterRecord {
        @Attribute(.unique) var requestID: UUID
        var data: Data

        init() {
            requestID = UUID()
            data = Data()
        }
    }

    @Model final class PendingConversationDeletion {
        @Attribute(.unique) var conversationID: UUID
        var deletedAt: Date

        init() {
            conversationID = UUID()
            deletedAt = Date()
        }
    }

    @Model final class PendingMemoryDeletion {
        @Attribute(.unique) var memoryID: UUID
        var deletedAt: Date

        init() {
            memoryID = UUID()
            deletedAt = Date()
        }
    }

    @Model final class PendingSyncEntityDeletion {
        @Attribute(.unique) var key: String
        var kindRaw: String
        var entityID: UUID
        var deletedAt: Date

        init() {
            key = ""
            kindRaw = ""
            entityID = UUID()
            deletedAt = Date()
        }
    }

    @Model final class PendingProviderActivation {
        @Attribute(.unique) var providerID: UUID
        var credentialID: UUID
        var providerUpdatedAt: Date
        var profileScope: String

        init() {
            providerID = UUID()
            credentialID = UUID()
            providerUpdatedAt = Date()
            profileScope = ""
        }
    }
}
