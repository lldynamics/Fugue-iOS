import Foundation
import FugueCore
import FugueLLM

struct BackupFormatProbe: Decodable {
    let formatVersion: Int
}

/// Pre-materialization record & revision budget verifier run before constructing the full object graph.
struct BackupJSONImportShape: Decodable {
    enum Shape { case plain, encrypted, hot, cold }
    static let shapeKey = CodingUserInfoKey(rawValue: "backupImportShape")!
    enum Key: String, CodingKey {
        case archive, versionedArchive, formatVersion, conversations, hotConversations, messages, assistanceSettings, assistanceMetadata, revisions, attachments
        case providers, presets, requests, memories, books, annotations, tombstones, restorations
        case workspaceDocuments, standaloneProjects, personaProfiles, shelfPositions, memoryCollections, blindCases, capabilityProbes, mcpServers
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }
    private enum MCPKey: String, CodingKey { case disabledToolNames, discoveredTools }

    // Only fields consumed by the metadata model can contain retained collections.
    // Avoid enumerating arbitrary unknown JSON object keys during preflight.
    private static let metadataCollectionFields = [
        "claimChecks", "statements", "arenaDecisions", "answers", "tags", "selectedMemoryIDs",
        "fallbackNotices", "revisions", "attachments", "editedVersions", "proposedMemories",
        "handledMemories", "toolCalls", "personaExcerpts", "groupReactions", "search", "sources",
        "quotedMaterials", "historySelection", "selected", "_0", "tavilyQueries", "knowledgeEvidence", "passages", "bookReply", "excerpts"
    ].compactMap(AnyKey.init(stringValue:))

    private static let settingsCollectionFields = [
        "stageSummaries", "sourceIDs", "studyCheckpoint", "reviews", "attempts",
        "project", "bookIDs", "scopedMemoryIDs", "fallbackTargets", "knowledgeVolumeIDs",
        "groupMembers", "voicePractice", "targets", "learnerTurnIDs", "voiceMessageIDs", "interruptedTutorIDs"
    ].compactMap(AnyKey.init(stringValue:))

    private static let topLevelArrayKeys: [Key] = [
        .providers, .presets, .requests, .memories, .books, .annotations, .tombstones, .restorations,
        .workspaceDocuments, .standaloneProjects, .personaProfiles, .shelfPositions, .memoryCollections, .blindCases, .capabilityProbes, .mcpServers
    ]

    let recordsUsed: Int
    let revisionsUsed: Int

    init(from decoder: Decoder) throws {
        var records = BackupArchiveValidator.maximumJSONImportRecords
        var revisionsLeft = BackupArchiveValidator.maximumArchiveRevisions
        let shape = decoder.userInfo[Self.shapeKey] as? Shape ?? .plain
        if let root = try? decoder.container(keyedBy: Key.self) {
            let wrapper: Key?
            if shape == .encrypted {
                guard !(root.contains(.versionedArchive) && root.contains(.archive)),
                      !root.contains(.conversations), !root.contains(.hotConversations) else { throw BackupError.unrecognizedFormat }
                wrapper = root.contains(.versionedArchive) ? .versionedArchive : .archive
            } else {
                guard !root.contains(.archive), !root.contains(.versionedArchive) else { throw BackupError.unrecognizedFormat }
                wrapper = nil
            }
            let archive = try wrapper.map { try root.nestedContainer(keyedBy: Key.self, forKey: $0) } ?? root
            guard !(archive.contains(.hotConversations) && archive.contains(.conversations)) else { throw BackupError.unrecognizedFormat }
            let version = try archive.decode(Int.self, forKey: .formatVersion)
            guard version <= BackupArchive.currentFormatVersion else { throw BackupError.newerFormat(version) }
            for key in Self.topLevelArrayKeys {
                if var items = try Self.nonNilUnkeyed(in: archive, forKey: key) {
                    try Self.count(items, limit: records, budget: &records)
                    if key == .mcpServers {
                        while !items.isAtEnd {
                            let server = try items.nestedContainer(keyedBy: MCPKey.self)
                            if server.contains(.disabledToolNames), try !server.decodeNil(forKey: .disabledToolNames) {
                                var names = try server.nestedUnkeyedContainer(forKey: .disabledToolNames)
                                try Self.count(names, limit: MCPServerStore.maximumImportedDisabledToolNames, budget: &records)
                                while !names.isAtEnd {
                                    guard try names.decode(String.self).utf8.count <= 128 else { throw BackupError.fileTooLarge }
                                }
                            }
                            if server.contains(.discoveredTools), try !server.decodeNil(forKey: .discoveredTools) {
                                let tools = try server.nestedUnkeyedContainer(forKey: .discoveredTools)
                                try Self.count(tools, limit: RemoteMCPClient.maximumToolsPerServer, budget: &records)
                            }
                        }
                    }
                }
            }
            let key: Key = shape == .hot ? .hotConversations : .conversations
            var conversations = try archive.nestedUnkeyedContainer(forKey: key)
            try Self.checkConversations(&conversations, records: &records, revisionsLeft: &revisionsLeft, legacy: false)
        } else {
            guard shape == .plain else { throw BackupError.unrecognizedFormat }
            var conversations = try decoder.unkeyedContainer()
            try Self.checkConversations(&conversations, records: &records, revisionsLeft: &revisionsLeft, legacy: true)
        }
        recordsUsed = BackupArchiveValidator.maximumJSONImportRecords - records
        revisionsUsed = BackupArchiveValidator.maximumArchiveRevisions - revisionsLeft
    }

    private static func nonNilUnkeyed(
        in container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) throws -> (any UnkeyedDecodingContainer)? {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return nil }
        return try container.nestedUnkeyedContainer(forKey: key)
    }

    private static func count(_ items: any UnkeyedDecodingContainer, limit: Int, budget: inout Int) throws {
        guard let count = items.count, count <= limit, count <= budget else { throw BackupError.fileTooLarge }
        budget -= count
    }

    /// Bound collections retained in assistance metadata before materializing the model graph.
    private static func checkMetadata(_ decoder: Decoder, field: String = "", depth: Int = 0, records: inout Int) throws {
        guard depth <= 64 else { throw BackupError.fileTooLarge }
        if let object = try? decoder.container(keyedBy: AnyKey.self) {
            for key in metadataCollectionFields where object.contains(key) {
                try checkMetadata(object.superDecoder(forKey: key), field: key.stringValue, depth: depth + 1, records: &records)
            }
        } else if var items = try? decoder.unkeyedContainer() {
            let path = decoder.codingPath.suffix(3).map(\.stringValue)
            let limit: Int
            if field == "attachments" {
                limit = AttachmentProcessor.maximumAttachmentCount
            } else if path == ["historySelection", "selected", "_0"] {
                limit = BackupArchiveValidator.maximumImportedMessagesPerConversation
            } else {
                limit = 1_024
            }
            try count(items, limit: limit, budget: &records)
            while !items.isAtEnd {
                try checkMetadata(items.superDecoder(), depth: depth + 1, records: &records)
            }
        }
    }

    /// Bound collections retained in conversation assistance settings before materializing the model graph.
    private static func checkSettings(_ decoder: Decoder, field: String = "", depth: Int = 0, records: inout Int) throws {
        guard depth <= 64 else { throw BackupError.fileTooLarge }
        if let object = try? decoder.container(keyedBy: AnyKey.self) {
            for key in settingsCollectionFields where object.contains(key) {
                try checkSettings(object.superDecoder(forKey: key), field: key.stringValue, depth: depth + 1, records: &records)
            }
        } else if var items = try? decoder.unkeyedContainer() {
            let limit: Int
            if field == "bookIDs" {
                limit = 12
            } else if field == "sourceIDs" {
                limit = 24
            } else {
                limit = 1_024
            }
            try count(items, limit: limit, budget: &records)
            while !items.isAtEnd {
                try checkSettings(items.superDecoder(), depth: depth + 1, records: &records)
            }
        }
    }

    private static func checkConversations(
        _ conversations: inout any UnkeyedDecodingContainer,
        records: inout Int,
        revisionsLeft: inout Int,
        legacy: Bool
    ) throws {
        try count(conversations, limit: records, budget: &records)
        while !conversations.isAtEnd {
            let conversation = try conversations.nestedContainer(keyedBy: Key.self)
            var messages = try conversation.nestedUnkeyedContainer(forKey: .messages)
            guard (messages.count ?? Int.max) <= BackupArchiveValidator.maximumImportedMessagesPerConversation else {
                throw BackupError.conversationMessageLimit
            }
            try count(messages, limit: records, budget: &records)
            guard !legacy else { continue }
            if conversation.contains(.assistanceSettings), try !conversation.decodeNil(forKey: .assistanceSettings) {
                try checkSettings(conversation.superDecoder(forKey: .assistanceSettings), records: &records)
            }
            while !messages.isAtEnd {
                let message = try messages.nestedContainer(keyedBy: Key.self)
                let attachments = try message.nestedUnkeyedContainer(forKey: .attachments)
                try count(attachments, limit: AttachmentProcessor.maximumAttachmentCount, budget: &records)
                if message.contains(.assistanceMetadata), try !message.decodeNil(forKey: .assistanceMetadata) {
                    let meta = try message.nestedContainer(keyedBy: Key.self, forKey: .assistanceMetadata)
                    if let revisions = try nonNilUnkeyed(in: meta, forKey: .revisions) {
                        try count(revisions, limit: BackupArchiveValidator.maximumRevisionsPerMessage, budget: &revisionsLeft)
                    }
                    try checkMetadata(message.superDecoder(forKey: .assistanceMetadata), records: &records)
                }
            }
        }
    }
}

/// Lower-bound byte & revision counter enforced before serializing or accepting a backup archive.
struct BackupContentBudget {
    var remaining: Int
    var remainingRevisions = BackupArchiveValidator.maximumArchiveRevisions

    mutating func count(_ value: String?) throws { try countBytes(value?.utf8.count ?? 0) }
    mutating func countBytes(_ bytes: Int) throws { guard bytes <= remaining else { throw BackupError.fileTooLarge }; remaining -= bytes }
    mutating func countAttachments(_ items: [MessageAttachment]) throws { for item in items { try countAttachment(item) } }

    mutating func countAttachment(_ attachment: MessageAttachment) throws {
        try count(attachment.dataBase64)
        try count(attachment.extractedText)
        for version in attachment.editedVersions ?? [] {
            try count(version.instruction)
            try countBytes((version.png.count / 3 + 1) * 4)
        }
    }

    mutating func count(_ chat: ConversationBackup) throws {
        if let settings = chat.assistanceSettings {
            try count(settings.linkedFriendName)
            if let project = settings.project {
                try count(project.name)
                try count(project.instruction)
                try count(project.notes)
                for item in project.tasks ?? [] { try count(item.title) }
                try count(project.defaultModelID)
            }
            for stage in settings.stageSummaries ?? [] {
                try count(stage.notes.conclusions)
                try count(stage.notes.openQuestions)
                try count(stage.notes.nextSteps)
            }
            if let study = settings.studyCheckpoint {
                try count(study.goal)
                try count(study.stickingPoint)
                try count(study.nextQuestion)
                try count(study.material)
                for review in study.reviews ?? [] {
                    try count(review.question)
                    for attempt in review.attempts {
                        try count(attempt.answer)
                        try count(attempt.explanation)
                    }
                    try count(review.stableKey)
                }
            }
        }
        for message in chat.messages {
            try BackupArchiveValidator.countRevisions(in: message, remaining: &remainingRevisions)
            try count(message.content)
            try count(message.reasoningContent)
            try count(message.assistanceMetadata?.bookmarkedText)
            try count(message.assistanceMetadata?.quotedExcerpt)
            for material in message.assistanceMetadata?.quotedMaterials ?? [] {
                try count(material.text)
            }
            for check in message.assistanceMetadata?.claimChecks ?? [] {
                try count(check.checkedText)
                try count(check.model)
                for statement in check.statements {
                    try count(statement.text)
                    try count(statement.quote)
                    try count(statement.citation?.excerpt)
                }
            }
            for decision in message.assistanceMetadata?.arenaDecisions ?? [] {
                try count(decision.question)
                try count(decision.reason)
                for tag in decision.tags { try count(tag) }
                for answer in decision.answers {
                    try count(answer.content)
                    try countAttachments(answer.attachments)
                }
            }
            for revision in message.assistanceMetadata?.revisions ?? [] {
                try count(revision.content)
                try count(revision.reasoningContent)
                try countAttachments(revision.attachments)
            }
            try countAttachments(message.attachments)
        }
    }

    mutating func count(_ book: BookVolume.Snapshot) throws {
        for chapter in book.resolvedChapters() { try count(chapter.text) }
    }
}

/// Pure backup size, schema, attachment, and URL portability validation policies.
enum BackupArchiveValidator {
    static let maximumFileBytes = 256 * 1024 * 1024
    static let maximumImportedMessagesPerConversation = 50_000
    static let maximumRevisionsPerMessage = 256
    static let maximumArchiveRevisions = 50_000
    static let maximumJSONImportRecords = 300_000

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601; return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }

    static func validateFileSize(_ bytes: Int) throws { guard bytes <= maximumFileBytes else { throw BackupError.fileTooLarge } }

    static func countRevisions(in message: MessageBackup, remaining: inout Int) throws {
        let count = message.assistanceMetadata?.revisions.count ?? 0
        guard count <= maximumRevisionsPerMessage, count <= remaining else { throw BackupError.fileTooLarge }
        remaining -= count
    }

    static func portableHeader(_ header: CustomHeader) -> CustomHeader {
        var copy = header
        if copy.isSecret || CustomHeader.looksSensitive(copy.key) { copy.isSecret = true; copy.value = "" }
        return copy
    }

    private static let portableAPIPaths: Set<String> = [
        "", "v1", "v2", "v3", "v4", "v1beta", "api/v1", "openai/v1",
        "anthropic/v1", "chat/completions", "v1/chat/completions", "messages", "v1/messages"
    ]
    private static let slashChars = CharacterSet(charactersIn: "/")

    /// Only conventional API paths can be carried verbatim. A custom relay can put a
    /// credential anywhere in its path, even without a recognizable key prefix.
    static func portableBaseURL(_ raw: String) -> String {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: address),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil,
              url.fragment == nil || url.fragment == "" else { return "" }
        return portableAPIPaths.contains(url.percentEncodedPath.trimmingCharacters(in: slashChars)) ? address : ""
    }

    static func validateRestoredAttachments(archive: BackupArchive, drafts: [UUID: ChatDraft]?, store: CASBlobStore) throws {
        func validate(_ items: [MessageAttachment]) throws {
            guard MessageAttachment.encodedPayloadSize(items, in: store) != nil else { throw AttachmentError.limit }
        }
        for conversation in archive.conversations {
            for message in conversation.messages {
                try validate(message.attachments)
                for revision in message.assistanceMetadata?.revisions ?? [] { try validate(revision.attachments) }
                for decision in message.assistanceMetadata?.arenaDecisions ?? [] {
                    for answer in decision.answers { try validate(answer.attachments) }
                }
            }
        }
        for draft in drafts?.values ?? [:].values { try validate(draft.attachments) }
        for item in archive.blindCases ?? [] { try validate(item.attachments) }
    }

    static func checkContentSize(_ archive: BackupArchive, limit: Int) throws {
        var budget = BackupContentBudget(remaining: limit)
        for chat in archive.conversations { try budget.count(chat) }
        for book in archive.books ?? [] { try budget.count(book) }
        for item in archive.blindCases ?? [] {
            try budget.count(item.prompt); try budget.count(item.rubric); try budget.countAttachments(item.attachments)
            for round in item.rounds {
                try budget.count(round.vote)
                for answer in round.answers { try budget.count(answer.model); try budget.count(answer.text) }
            }
        }
    }
}
