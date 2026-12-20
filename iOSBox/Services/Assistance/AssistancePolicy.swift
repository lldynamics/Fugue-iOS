import Foundation
import FugueCore
import FugueLLM

private struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct IgnoredElement: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            if let value = try? container.decode(Element.self) {
                decoded.append(value)
            } else {
                _ = try? container.decode(IgnoredElement.self)
            }
        }
        elements = decoded
    }
}

private extension KeyedDecodingContainer {
    func decodeLossyArrayIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) -> [T]? {
        guard contains(key), (try? decodeNil(forKey: key)) != true else { return nil }
        return (try? decode(LossyDecodableArray<T>.self, forKey: key))?.elements
    }
}

struct AssistanceSettings: Codable, Equatable {
    var stageSummaries: [ConversationStage]?
    var studyCheckpoint: StudyCheckpoint?
    var project: ChatProject?
    var voicePractice: PracticeLesson?
    var scopedMemoryIDs: Set<UUID>?
    var linkedFriendName: String?
    var usePersonalMemory = false
    var automaticRouting = false
    var imageTarget: ResolvedModelTarget?
    var codeTarget: ResolvedModelTarget?
    var fallbackEnabled = false
    var fallbackTargets: [ResolvedModelTarget] = []
    var fallbackOnExtendedErrors = false
    var enablePromptCaching = true
    var enableAgentTools = false
    var enableNativeGrounding = false
    var autoGenerateTitle = false
    var knowledgeVolumeIDs: [UUID] = []
    var isGroupMode = false
    var bookFriend: BookFriend?
    var privatePersona: GroupMember?
    var companionBookID: UUID?
    var groupMembers: [GroupMember] = []
    var groupSpeakingMode: GroupSpeakingMode = .smartRelay
    var groupSpeechStyle: GroupSpeechStyle = .naturalShort
    var groupMaxRelayTurns: Int = 3
    var groupSplitShortBubbles = true

    init(
        usePersonalMemory: Bool = false,
        automaticRouting: Bool = false,
        imageTarget: ResolvedModelTarget? = nil,
        codeTarget: ResolvedModelTarget? = nil,
        fallbackEnabled: Bool = false,
        fallbackTargets: [ResolvedModelTarget] = [],
        enablePromptCaching: Bool = true,
        enableAgentTools: Bool = false,
        autoGenerateTitle: Bool = false,
        isGroupMode: Bool = false,
        groupMembers: [GroupMember] = [],
        groupSpeakingMode: GroupSpeakingMode = .smartRelay,
        groupSpeechStyle: GroupSpeechStyle = .naturalShort,
        groupMaxRelayTurns: Int = 3,
        groupSplitShortBubbles: Bool = true
    ) {
        self.usePersonalMemory = usePersonalMemory
        self.automaticRouting = automaticRouting
        self.imageTarget = imageTarget
        self.codeTarget = codeTarget
        self.fallbackEnabled = fallbackEnabled
        self.fallbackTargets = fallbackTargets
        self.enablePromptCaching = enablePromptCaching
        self.enableAgentTools = enableAgentTools
        self.autoGenerateTitle = autoGenerateTitle
        self.isGroupMode = isGroupMode
        self.groupMembers = groupMembers
        self.groupSpeakingMode = groupSpeakingMode
        self.groupSpeechStyle = groupSpeechStyle
        self.groupMaxRelayTurns = groupMaxRelayTurns
        self.groupSplitShortBubbles = groupSplitShortBubbles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stageSummaries = c.decodeLossyArrayIfPresent(ConversationStage.self, forKey: .stageSummaries)
        studyCheckpoint = try? c.decodeIfPresent(StudyCheckpoint.self, forKey: .studyCheckpoint)
        project = try? c.decodeIfPresent(ChatProject.self, forKey: .project)
        voicePractice = try? c.decodeIfPresent(PracticeLesson.self, forKey: .voicePractice)
        scopedMemoryIDs = try? c.decodeIfPresent(Set<UUID>.self, forKey: .scopedMemoryIDs)
        linkedFriendName = LinkedConversationFriend.normalizedName(try? c.decodeIfPresent(String.self, forKey: .linkedFriendName))
        usePersonalMemory = (try? c.decodeIfPresent(Bool.self, forKey: .usePersonalMemory)) ?? false
        automaticRouting = (try? c.decodeIfPresent(Bool.self, forKey: .automaticRouting)) ?? false
        imageTarget = try? c.decodeIfPresent(ResolvedModelTarget.self, forKey: .imageTarget)
        codeTarget = try? c.decodeIfPresent(ResolvedModelTarget.self, forKey: .codeTarget)
        fallbackEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .fallbackEnabled)) ?? false
        fallbackTargets = c.decodeLossyArrayIfPresent(ResolvedModelTarget.self, forKey: .fallbackTargets) ?? []
        fallbackOnExtendedErrors = (try? c.decodeIfPresent(Bool.self, forKey: .fallbackOnExtendedErrors)) ?? false
        enablePromptCaching = (try? c.decodeIfPresent(Bool.self, forKey: .enablePromptCaching)) ?? true
        enableAgentTools = (try? c.decodeIfPresent(Bool.self, forKey: .enableAgentTools)) ?? false
        enableNativeGrounding = (try? c.decodeIfPresent(Bool.self, forKey: .enableNativeGrounding)) ?? false
        autoGenerateTitle = (try? c.decodeIfPresent(Bool.self, forKey: .autoGenerateTitle)) ?? false
        knowledgeVolumeIDs = c.decodeLossyArrayIfPresent(UUID.self, forKey: .knowledgeVolumeIDs) ?? []
        isGroupMode = (try? c.decodeIfPresent(Bool.self, forKey: .isGroupMode)) ?? false
        bookFriend = try? c.decodeIfPresent(BookFriend.self, forKey: .bookFriend)
        privatePersona = try? c.decodeIfPresent(GroupMember.self, forKey: .privatePersona)
        companionBookID = try? c.decodeIfPresent(UUID.self, forKey: .companionBookID)
        groupMembers = c.decodeLossyArrayIfPresent(GroupMember.self, forKey: .groupMembers) ?? []
        groupSpeakingMode = (try? c.decodeIfPresent(GroupSpeakingMode.self, forKey: .groupSpeakingMode)) ?? .smartRelay
        groupSpeechStyle = (try? c.decodeIfPresent(GroupSpeechStyle.self, forKey: .groupSpeechStyle)) ?? .naturalShort
        groupMaxRelayTurns = min(max((try? c.decodeIfPresent(Int.self, forKey: .groupMaxRelayTurns)) ?? 3, 1), 10)
        groupSplitShortBubbles = (try? c.decodeIfPresent(Bool.self, forKey: .groupSplitShortBubbles)) ?? true
    }
}

struct GenerationOptions: Equatable, Sendable {
    var retryReplyID: UUID?
    var selectedMemoryIDs: Set<UUID>?
    var omitMemory = false
    var omitKnowledge = false
    var searchQuery: String?
    var approvedSearchDestination: WebSearchDestination?
    var searchDestinationWasReviewed = false
    var quotedExcerpt: String?
    var quoteOrigin: QuoteOrigin?
    var quotedMaterials: [ChatMaterial]?
    var historySelection: TurnHistorySelection?
    var overrideTarget: ResolvedModelTarget?
    var pickedMentions: [PickedGroupMention] = []
    var automaticAIPlan: AutomaticAIRecipientPlan?
}

struct TurnBudget: Codable, Equatable, Sendable {
    let currency: String
    let amount: Double

    func needsConfirmation(estimate: Double?, spent: Double = 0) -> Bool {
        guard let estimate, estimate.isFinite, spent.isFinite, amount.isFinite else { return true }
        return estimate + spent > amount
    }
}

struct ComposerRequestOptions: Equatable, Sendable {
    var budget: TurnBudget?
    var retryReplyID: UUID?
    var retryMemoryIDs: [UUID]?
    var historySelection: TurnHistorySelection?
    var useSearch = false
    var readsProviderPage = false
    var searchQuery = ""
    var omitMemory = false
    var omitKnowledge = false
    var temporaryTarget: ResolvedModelTarget?

    mutating func setSearch(_ enabled: Bool, draft: String) {
        useSearch = enabled
        if !enabled { readsProviderPage = false }
        if enabled && searchQuery.isEmpty {
            searchQuery = TavilySearchClient.suggestedManualQuery(draft)
        }
    }

    @MainActor
    func forSend(in chat: Conversation, quote: String?, quoteOrigin: QuoteOrigin? = nil, materials: [ChatMaterial]? = nil) -> GenerationOptions {
        GenerationOptions(
            retryReplyID: retryReplyID,
            selectedMemoryIDs: retryMemoryIDs.map { Set($0) },
            omitMemory: omitMemory && chat.hasPersonalMemoryOptions,
            omitKnowledge: omitKnowledge && !chat.assistanceSettings.knowledgeVolumeIDs.isEmpty,
            searchQuery: useSearch ? searchQuery : nil,
            quotedExcerpt: quote,
            quoteOrigin: quote == nil ? nil : quoteOrigin,
            quotedMaterials: ChatMaterial.validated(materials, text: quote),
            historySelection: chat.isGroupMode ? nil : historySelection,
            overrideTarget: chat.isGroupMode ? nil : temporaryTarget
        )
    }

    mutating func finishSend(_ outcome: SendOutcome, draftUnchanged: Bool) {
        if outcome == .sent && draftUnchanged { self = Self() }
    }
}

struct MessageRevision: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var claimChecks: [ClaimCheckRecord]?
    var content: String
    var reasoningContent: String
    var attachments: [MessageAttachment] = []
    var providerID: UUID?
    var providerName: String
    var modelID: String
    var modelDisplayName: String
    var accentHex: String
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var latencyMs: Int?
    var thinkingDurationMs: Int?
    var personaExcerpts: [PersonaExcerpt]?
    var privateSpeaker: PersonaByline?
    var knowledgeEvidence: KnowledgeEvidence?
    var search: SearchEvidence?
    var requestedSearchQuery: String?
    var bookReply: BookReplyEvidence?
    var toolCalls: [ToolCallRecord]?
    var isPersonaSimulation = false
    var finishReason: String?
    var createdAt: Date

    var hasContent: Bool { !content.isEmpty || !reasoningContent.isEmpty || !attachments.isEmpty }

    func representsSameReply(as other: Self) -> Bool {
        content == other.content && reasoningContent == other.reasoningContent &&
        attachments == other.attachments && (providerID == nil || other.providerID == nil || providerID == other.providerID) &&
        (modelID.isEmpty || other.modelID.isEmpty || modelID == other.modelID) &&
        (privateSpeaker == nil || other.privateSpeaker == nil || privateSpeaker == other.privateSpeaker) &&
        (knowledgeEvidence == nil || other.knowledgeEvidence == nil || knowledgeEvidence == other.knowledgeEvidence) &&
        // Backup dates are rounded to whole seconds. Compare source content rather
        // than timestamps so an import cannot duplicate the same reply.
        search?.query == other.search?.query && search?.sources == other.search?.sources &&
        search?.tavilyQueries == other.search?.tavilyQueries && requestedSearchQuery == other.requestedSearchQuery &&
        bookReply == other.bookReply && personaExcerpts == other.personaExcerpts &&
        (toolCalls == nil || other.toolCalls == nil || toolCalls == other.toolCalls) &&
        isPersonaSimulation == other.isPersonaSimulation
    }

    init(
        id: UUID = UUID(),
        content: String,
        reasoningContent: String,
        attachments: [MessageAttachment] = [],
        providerID: UUID? = nil,
        providerName: String,
        modelID: String,
        modelDisplayName: String,
        accentHex: String,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        cachedTokens: Int? = nil,
        latencyMs: Int? = nil,
        thinkingDurationMs: Int? = nil,
        finishReason: String? = nil,
        isPersonaSimulation: Bool = false,
        bookReply: BookReplyEvidence? = nil,
        personaExcerpts: [PersonaExcerpt]? = nil,
        privateSpeaker: PersonaByline? = nil,
        knowledgeEvidence: KnowledgeEvidence? = nil,
        search: SearchEvidence? = nil,
        requestedSearchQuery: String? = nil,
        toolCalls: [ToolCallRecord]? = nil,
        claimChecks: [ClaimCheckRecord]? = nil, createdAt: Date
    ) {
        self.id = id
        self.claimChecks = claimChecks
        self.content = content
        self.reasoningContent = reasoningContent
        self.attachments = attachments
        self.providerID = providerID
        self.providerName = providerName
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.accentHex = accentHex
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.latencyMs = latencyMs
        self.thinkingDurationMs = thinkingDurationMs
        self.finishReason = finishReason
        self.isPersonaSimulation = isPersonaSimulation
        self.bookReply = bookReply
        self.personaExcerpts = personaExcerpts
        self.privateSpeaker = privateSpeaker
        self.knowledgeEvidence = knowledgeEvidence
        self.search = search
        self.requestedSearchQuery = requestedSearchQuery
        self.toolCalls = toolCalls
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        claimChecks = try? c.decode([ClaimCheckRecord].self, forKey: .claimChecks)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        reasoningContent = try c.decodeIfPresent(String.self, forKey: .reasoningContent) ?? ""
        attachments = try c.decodeIfPresent([MessageAttachment].self, forKey: .attachments) ?? []
        providerID = try c.decodeIfPresent(UUID.self, forKey: .providerID)
        providerName = try c.decodeIfPresent(String.self, forKey: .providerName) ?? ""
        modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? ""
        modelDisplayName = try c.decodeIfPresent(String.self, forKey: .modelDisplayName) ?? ""
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? "#3F6EF6"
        promptTokens = try c.decodeIfPresent(Int.self, forKey: .promptTokens)
        completionTokens = try c.decodeIfPresent(Int.self, forKey: .completionTokens)
        cachedTokens = try c.decodeIfPresent(Int.self, forKey: .cachedTokens)
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
        thinkingDurationMs = try c.decodeIfPresent(Int.self, forKey: .thinkingDurationMs)
        privateSpeaker = try c.decodeIfPresent(PersonaByline.self, forKey: .privateSpeaker)
        knowledgeEvidence = try c.decodeIfPresent(KnowledgeEvidence.self, forKey: .knowledgeEvidence)
        search = try c.decodeIfPresent(SearchEvidence.self, forKey: .search)
        requestedSearchQuery = try c.decodeIfPresent(String.self, forKey: .requestedSearchQuery)
        toolCalls = c.decodeLossyArrayIfPresent(ToolCallRecord.self, forKey: .toolCalls)
        personaExcerpts = try c.decodeIfPresent([PersonaExcerpt].self, forKey: .personaExcerpts)
        bookReply = try c.decodeIfPresent(BookReplyEvidence.self, forKey: .bookReply)
        isPersonaSimulation = try c.decodeIfPresent(Bool.self, forKey: .isPersonaSimulation) ?? false
        finishReason = try c.decodeIfPresent(String.self, forKey: .finishReason)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

enum ToolCallStatus: String, Codable, Equatable, Sendable {
    case queued
    case awaitingApproval
    case running
    case succeeded
    case failed
    case denied
    case cancelled

    var isActive: Bool {
        switch self {
        case .queued, .awaitingApproval, .running:
            return true
        case .succeeded, .failed, .denied, .cancelled:
            return false
        }
    }

    var isTerminal: Bool { !isActive }
}

enum ToolCallKind: String, Codable, Equatable, Sendable {
    case webSearch
    case searchDocuments
    case proposeMemory
    case mcp
    case other
}

struct ToolCallRecord: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var argumentsSummary: String
    var resultSummary: String
    var succeeded: Bool
    var rawToolName: String? = nil
    var kind: ToolCallKind? = nil
    var serverName: String? = nil
    var round: Int? = nil
    var status: ToolCallStatus? = nil
    var durationMs: Int? = nil
    var argumentsPreview: String? = nil
    var argumentsTruncated: Bool? = nil
    var outputPreview: String? = nil
    var outputTruncated: Bool? = nil
    var errorDetail: String? = nil
    var httpStatus: Int? = nil
    var requestRecordID: UUID? = nil
    var startedAt: Date? = nil

    var effectiveStatus: ToolCallStatus {
        status ?? (succeeded ? .succeeded : .failed)
    }

    var effectiveRound: Int {
        max(1, round ?? 1)
    }

    var effectiveKind: ToolCallKind {
        if let kind { return kind }
        let candidate = rawToolName ?? name
        switch candidate {
        case "web_search": return .webSearch
        case "search_documents": return .searchDocuments
        case "propose_memory": return .proposeMemory
        default:
            if candidate.hasPrefix("mcp__") || serverName != nil || name.contains(" · ") {
                return .mcp
            }
            return .other
        }
    }

    init(
        id: String,
        name: String,
        argumentsSummary: String,
        resultSummary: String,
        succeeded: Bool,
        rawToolName: String? = nil,
        kind: ToolCallKind? = nil,
        serverName: String? = nil,
        round: Int? = nil,
        status: ToolCallStatus? = nil,
        durationMs: Int? = nil,
        argumentsPreview: String? = nil,
        argumentsTruncated: Bool? = nil,
        outputPreview: String? = nil,
        outputTruncated: Bool? = nil,
        errorDetail: String? = nil,
        httpStatus: Int? = nil,
        requestRecordID: UUID? = nil,
        startedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.argumentsSummary = argumentsSummary
        self.resultSummary = resultSummary
        self.succeeded = succeeded
        self.rawToolName = rawToolName
        self.kind = kind
        self.serverName = serverName
        self.round = round
        self.status = status
        self.durationMs = durationMs
        self.argumentsPreview = argumentsPreview
        self.argumentsTruncated = argumentsTruncated
        self.outputPreview = outputPreview
        self.outputTruncated = outputTruncated
        self.errorDetail = errorDetail
        self.httpStatus = httpStatus
        self.requestRecordID = requestRecordID
        self.startedAt = startedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        argumentsSummary = try c.decodeIfPresent(String.self, forKey: .argumentsSummary) ?? ""
        resultSummary = try c.decodeIfPresent(String.self, forKey: .resultSummary) ?? ""
        succeeded = try c.decodeIfPresent(Bool.self, forKey: .succeeded) ?? false
        rawToolName = try? c.decodeIfPresent(String.self, forKey: .rawToolName)
        kind = try? c.decodeIfPresent(ToolCallKind.self, forKey: .kind)
        serverName = try? c.decodeIfPresent(String.self, forKey: .serverName)
        round = try? c.decodeIfPresent(Int.self, forKey: .round)
        status = try? c.decodeIfPresent(ToolCallStatus.self, forKey: .status)
        durationMs = try? c.decodeIfPresent(Int.self, forKey: .durationMs)
        argumentsPreview = try? c.decodeIfPresent(String.self, forKey: .argumentsPreview)
        argumentsTruncated = try? c.decodeIfPresent(Bool.self, forKey: .argumentsTruncated)
        outputPreview = try? c.decodeIfPresent(String.self, forKey: .outputPreview)
        outputTruncated = try? c.decodeIfPresent(Bool.self, forKey: .outputTruncated)
        errorDetail = try? c.decodeIfPresent(String.self, forKey: .errorDetail)
        httpStatus = try? c.decodeIfPresent(Int.self, forKey: .httpStatus)
        requestRecordID = try? c.decodeIfPresent(UUID.self, forKey: .requestRecordID)
        startedAt = try? c.decodeIfPresent(Date.self, forKey: .startedAt)
    }
}

struct AssistanceMetadata: Codable {
    var claimChecks: [ClaimCheckRecord]?
    var practiceCard: PracticeCard?
    var arenaDecisions: [ArenaDecision]?
    var selectedMemoryIDs: Set<UUID>?
    var memoryCount = 0
    var omittedMemory = false
    var isLiveVoiceTranscript: Bool?
    var omittedKnowledge = false
    var requestedSearchQuery: String?
    var search: SearchEvidence?
    var routeNotice: String?
    var fallbackNotices: [String] = []
    var isContextDivider = false
    var isExcludedFromContext = false
    var isBookmarked = false
    var bookmarkUpdatedTimestamp: Double?
    var bookmarkedText: String?
    var quotedExcerpt: String?
    var quoteOrigin: QuoteOrigin?
    var quotedMaterials: [ChatMaterial]?
    var historySelection: TurnHistorySelection?
    var originalQuestionID: UUID?
    var revisions: [MessageRevision] = []
    var activeRevisionIndex: Int?
    var proposedMemories: [String] = []
    var handledMemories: [String] = []
    var toolCalls: [ToolCallRecord] = []
    var groupMemberID: UUID?
    var groupMemberName: String?
    var groupMemberTitle: String?
    var groupMemberEmoji: String?
    var privateSpeaker: PersonaByline?
    var isPersonaSimulation = false
    var personaExcerpts: [PersonaExcerpt]?
    var bookReply: BookReplyEvidence?
    var sourceNotice: GroupSourceNotice?
    var groupSpeechIntent: GroupSpeechIntent?
    var groupReplyToMessageID: UUID?
    var groupReplyToSpeaker: String?
    var groupReplyToExcerpt: String?
    var groupReactions: [GroupReaction] = []
    var groupAskedHost = false
    var knowledgeEvidence: KnowledgeEvidence?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        practiceCard = try? c.decodeIfPresent(PracticeCard.self, forKey: .practiceCard)
        claimChecks = c.decodeLossyArrayIfPresent(ClaimCheckRecord.self, forKey: .claimChecks)
        arenaDecisions = c.decodeLossyArrayIfPresent(ArenaDecision.self, forKey: .arenaDecisions)
        selectedMemoryIDs = try? c.decodeIfPresent(Set<UUID>.self, forKey: .selectedMemoryIDs)
        memoryCount = (try? c.decodeIfPresent(Int.self, forKey: .memoryCount)) ?? 0
        omittedMemory = (try? c.decodeIfPresent(Bool.self, forKey: .omittedMemory)) ?? false
        isLiveVoiceTranscript = try? c.decodeIfPresent(Bool.self, forKey: .isLiveVoiceTranscript)
        omittedKnowledge = (try? c.decodeIfPresent(Bool.self, forKey: .omittedKnowledge)) ?? false
        requestedSearchQuery = try? c.decodeIfPresent(String.self, forKey: .requestedSearchQuery)
        search = try? c.decodeIfPresent(SearchEvidence.self, forKey: .search)
        routeNotice = try? c.decodeIfPresent(String.self, forKey: .routeNotice)
        fallbackNotices = c.decodeLossyArrayIfPresent(String.self, forKey: .fallbackNotices) ?? []
        isContextDivider = (try? c.decodeIfPresent(Bool.self, forKey: .isContextDivider)) ?? false
        isExcludedFromContext = (try? c.decodeIfPresent(Bool.self, forKey: .isExcludedFromContext)) ?? false
        isBookmarked = (try? c.decodeIfPresent(Bool.self, forKey: .isBookmarked)) ?? false
        bookmarkedText = try? c.decodeIfPresent(String.self, forKey: .bookmarkedText)
        bookmarkUpdatedTimestamp = try? c.decodeIfPresent(Double.self, forKey: .bookmarkUpdatedTimestamp)
        quotedExcerpt = try? c.decodeIfPresent(String.self, forKey: .quotedExcerpt)
        quotedMaterials = ChatMaterial.validated(c.decodeLossyArrayIfPresent(ChatMaterial.self, forKey: .quotedMaterials), text: quotedExcerpt)
        originalQuestionID = try? c.decodeIfPresent(UUID.self, forKey: .originalQuestionID)
        historySelection = try? c.decodeIfPresent(TurnHistorySelection.self, forKey: .historySelection)
        quoteOrigin = quotedExcerpt == nil ? nil : (try? c.decodeIfPresent(QuoteOrigin.self, forKey: .quoteOrigin))
        revisions = c.decodeLossyArrayIfPresent(MessageRevision.self, forKey: .revisions) ?? []
        activeRevisionIndex = try? c.decodeIfPresent(Int.self, forKey: .activeRevisionIndex)
        proposedMemories = c.decodeLossyArrayIfPresent(String.self, forKey: .proposedMemories) ?? []
        handledMemories = c.decodeLossyArrayIfPresent(String.self, forKey: .handledMemories) ?? []
        toolCalls = c.decodeLossyArrayIfPresent(ToolCallRecord.self, forKey: .toolCalls) ?? []
        groupMemberID = try? c.decodeIfPresent(UUID.self, forKey: .groupMemberID)
        groupMemberName = try? c.decodeIfPresent(String.self, forKey: .groupMemberName)
        groupMemberTitle = try? c.decodeIfPresent(String.self, forKey: .groupMemberTitle)
        groupMemberEmoji = try? c.decodeIfPresent(String.self, forKey: .groupMemberEmoji)
        privateSpeaker = try? c.decodeIfPresent(PersonaByline.self, forKey: .privateSpeaker)
        isPersonaSimulation = (try? c.decodeIfPresent(Bool.self, forKey: .isPersonaSimulation)) ?? false
        personaExcerpts = c.decodeLossyArrayIfPresent(PersonaExcerpt.self, forKey: .personaExcerpts)
        bookReply = try? c.decodeIfPresent(BookReplyEvidence.self, forKey: .bookReply)
        sourceNotice = try? c.decodeIfPresent(GroupSourceNotice.self, forKey: .sourceNotice)
        groupSpeechIntent = try? c.decodeIfPresent(GroupSpeechIntent.self, forKey: .groupSpeechIntent)
        groupReplyToMessageID = try? c.decodeIfPresent(UUID.self, forKey: .groupReplyToMessageID)
        groupReplyToSpeaker = try? c.decodeIfPresent(String.self, forKey: .groupReplyToSpeaker)
        groupReplyToExcerpt = try? c.decodeIfPresent(String.self, forKey: .groupReplyToExcerpt)
        groupReactions = c.decodeLossyArrayIfPresent(GroupReaction.self, forKey: .groupReactions) ?? []
        groupAskedHost = (try? c.decodeIfPresent(Bool.self, forKey: .groupAskedHost)) ?? false
        knowledgeEvidence = try? c.decodeIfPresent(KnowledgeEvidence.self, forKey: .knowledgeEvidence)
    }

    var groupSpeakerName: String? {
        guard let name = groupMemberName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        let title = groupMemberTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? name : "\(title)·\(name)"
    }

    var groupSpeakerDisplayTitle: String? {
        guard let label = groupSpeakerName else { return nil }
        return isPersonaSimulation ? String(localized: "\(label) · AI 模拟") : label
    }

    func speakerByline(privateProfile: GroupMember?, accentHex: String) -> PersonaByline? {
        if let label = groupSpeakerName { return PersonaByline(label: label, emoji: groupMemberEmoji, accentHex: accentHex) }
        guard isPersonaSimulation, bookReply == nil else { return nil }
        return privateSpeaker ?? privateProfile.map(PersonaByline.init)
    }

    mutating func appendPersonaExcerpts(_ excerpts: [PersonaExcerpt]) {
        var used = personaExcerpts ?? []
        for excerpt in excerpts where !used.contains(excerpt) { used.append(excerpt) }
        personaExcerpts = used.isEmpty ? nil : used
    }

    var mayReferenceBook: Bool {
        if bookReply != nil || knowledgeEvidence != nil { return true }
        if case .book = quoteOrigin { return true }
        return quotedMaterials?.contains { material in
            if case .book = material.origin { return true }
            return false
        } == true
    }

    var requiresManualSearchRetryNotice: Bool {
        requestedSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ||
            (search != nil && search?.tavilyQueries != [])
    }

    var hasPersistedContent: Bool {
        claimChecks?.isEmpty == false || practiceCard != nil || arenaDecisions?.isEmpty == false || selectedMemoryIDs != nil || memoryCount > 0 || omittedMemory || isLiveVoiceTranscript == true || omittedKnowledge || requestedSearchQuery != nil || search != nil ||
        routeNotice != nil || !fallbackNotices.isEmpty || isContextDivider || isExcludedFromContext ||
        originalQuestionID != nil || historySelection != nil || isBookmarked || bookmarkUpdatedTimestamp != nil || quotedExcerpt != nil || quoteOrigin != nil || !revisions.isEmpty || activeRevisionIndex != nil ||
        !proposedMemories.isEmpty || !handledMemories.isEmpty || !toolCalls.isEmpty ||
        isPersonaSimulation || personaExcerpts?.isEmpty == false || bookReply != nil || sourceNotice != nil || groupMemberID != nil || groupMemberName != nil || groupMemberTitle != nil || groupMemberEmoji != nil || privateSpeaker != nil || groupReplyToMessageID != nil || groupReplyToSpeaker != nil || groupReplyToExcerpt != nil ||
        !groupReactions.isEmpty || groupAskedHost || groupSpeechIntent != nil || knowledgeEvidence != nil
    }
}

enum AssistancePolicy {
    private static let codeFileExtensions: Set<String> = [
        "swift", "py", "js", "ts", "tsx", "jsx", "rs", "go", "java", "kt", "c", "cpp", "h", "cs", "sql", "sh"
    ]

    @MainActor
    static func resolve(_ target: ResolvedModelTarget, providers: [ProviderConfig], requiresVision: Bool = false) -> ResolvedModelTarget? {
        resolve(providerID: target.providerID, modelID: target.modelID, providers: providers, requiresVision: requiresVision)
    }

    @MainActor
    static func resolve(providerID: UUID, modelID: String, providers: [ProviderConfig], requiresVision: Bool = false) -> ResolvedModelTarget? {
        guard let provider = providers.first(where: { $0.id == providerID && $0.isEnabled && !$0.isDeleted }),
              let spec = provider.enabledModels.first(where: { $0.id == modelID }),
              !requiresVision || spec.supportsVision else { return nil }
        return provider.makeTarget(for: spec)
    }

    static func isCode(text: String, attachments: [MessageAttachment]) -> Bool {
        text.contains("```") || attachments.contains { codeFileExtensions.contains(($0.fileName as NSString).pathExtension.lowercased()) }
    }

    @MainActor
    private static func resolveAlternate(_ candidate: ResolvedModelTarget?, primary: ResolvedModelTarget,
                                         providers: [ProviderConfig], requiresVision: Bool = false) -> ResolvedModelTarget? {
        guard let candidate, candidate.id != primary.id,
              providers.first(where: { $0.id == candidate.providerID })?.isReadyForChat == true else { return nil }
        return resolve(candidate, providers: providers, requiresVision: requiresVision)
    }

    @MainActor
    static func route(primary: ResolvedModelTarget, settings: AssistanceSettings, text: String,
                      attachments: [MessageAttachment], providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard settings.automaticRouting else { return resolve(primary, providers: providers) }
        if attachments.contains(where: { $0.kind == .image }) {
            return resolveAlternate(settings.imageTarget, primary: primary, providers: providers, requiresVision: true)
                ?? resolve(primary, providers: providers, requiresVision: true)
        }
        if isCode(text: text, attachments: attachments),
           let routed = resolveAlternate(settings.codeTarget, primary: primary, providers: providers) { return routed }
        return resolve(primary, providers: providers)
    }

    static let maxFallbackTargets = 5

    /// Retains each saved position so settings can identify stale or duplicate entries.
    static func fallbackAvailability(after primaryID: String?, configured: [ResolvedModelTarget],
                                     available: [ResolvedModelTarget], requiresVision: Bool = false) -> [ResolvedModelTarget?] {
        guard let primaryID else { return Array(repeating: nil, count: configured.count) }
        var seen = Set([primaryID])
        return configured.enumerated().map { index, candidate in
            guard index < maxFallbackTargets, seen.insert(candidate.id).inserted,
                  let live = available.first(where: { $0.id == candidate.id }),
                  !requiresVision || live.supportsVision else { return nil }
            return live
        }
    }

    @MainActor
    static func fallbacks(after primary: ResolvedModelTarget, settings: AssistanceSettings,
                          providers: [ProviderConfig], requiresVision: Bool) -> [ResolvedModelTarget] {
        guard settings.fallbackEnabled, !settings.fallbackTargets.isEmpty else { return [] }
        let configured = Array(settings.fallbackTargets.prefix(maxFallbackTargets))
        let providerIDs = Set(configured.map(\.providerID))
        let available = ProviderConfig.readyTargets(in: providers.filter { providerIDs.contains($0.id) })
        return fallbackAvailability(after: primary.id, configured: configured, available: available,
                                    requiresVision: requiresVision).compactMap { $0 }
    }

    static func mayFallback(_ error: Error, receivedOutput: Bool, abnormalFinish: Bool,
                            includeExtendedErrors: Bool = false) -> Bool {
        guard !receivedOutput, !abnormalFinish, !(error is CancellationError) else { return false }
        if case LLMError.httpError(let status, _) = error {
            return [429, 502, 503, 504, 529].contains(status) || (includeExtendedErrors && [402, 404, 500].contains(status))
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut
    }
}
