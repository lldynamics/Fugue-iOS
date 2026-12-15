import Foundation
import SwiftData
@testable import iOSBox
import FugueCore

/// The four entities whose persistent layout changed at the CAS cutover.
/// The remaining entities have the same stored properties in both releases.
enum LegacySchemaV11: VersionedSchema {
    static let versionIdentifier = Schema.Version(11, 0, 0)
    static var models: [any PersistentModel.Type] {
        [ProviderConfig.self, AssistantPreset.self, Conversation.self, ChatMessage.self,
         RequestRecord.self, PersonalMemory.self, BookVolume.self, PersonaProfile.self,
         ShelfReadingState.self, ReadingAnnotation.self, PracticeMeterRecord.self]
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

        init(id: UUID = UUID()) {
            self.id = id
            name = ""
            protocolRaw = ""
            baseURL = ""
            iconSymbol = ""
            accentHex = ""
            isEnabled = true
            sortOrder = 0
            modelsData = Data()
            headersData = Data()
            notes = ""
            let now = Date()
            createdAt = now
            updatedAt = now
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

        @Relationship(deleteRule: .cascade, inverse: \ChatMessage.conversation)
        var messages: [ChatMessage] = []

        init(title: String) {
            id = UUID()
            self.title = title
            isPinned = false
            assistantEmoji = ""
            systemPrompt = ""
            temperature = 0.7
            useCustomTemperature = true
            topP = 1
            maxOutputTokens = 0
            contextMessageLimit = 20
            enableThinking = true
            thinkingBudgetTokens = 4096
            isArenaMode = false
            primaryTargetData = Data()
            arenaTargetsData = Data()
            let now = Date()
            createdAt = now
            updatedAt = now
        }
    }

    @Model final class ChatMessage {
        @Attribute(.unique) var id: UUID
        var roleRaw: String
        var content: String
        var reasoningContent: String
        @Attribute(.externalStorage) var attachmentsData: Data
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

        init(role: MessageRole, content: String, sortIndex: Int) {
            id = UUID()
            roleRaw = role.rawValue
            self.content = content
            reasoningContent = ""
            attachmentsData = Data()
            providerName = ""
            modelID = ""
            modelDisplayName = ""
            accentHex = ""
            isSelectedInGroup = true
            isStreaming = false
            self.sortIndex = sortIndex
            createdAt = Date()
        }
    }

    @Model final class BookVolume {
        @Attribute(.unique) var id: UUID
        var title: String
        var chapterTitles: [String]
        var importedAt: Date
        var manuscriptByteCount: Int?
        @Attribute(.externalStorage) var manuscript: Data

        init(title: String, chapterTitles: [String], manuscript: Data) {
            id = UUID()
            self.title = title
            self.chapterTitles = chapterTitles
            self.manuscript = manuscript
            manuscriptByteCount = manuscript.count
            importedAt = Date()
        }
    }
}
