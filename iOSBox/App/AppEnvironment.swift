import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import Observation

/// Central dependency injection container uniting app-wide services for Phase 3/4 views.
@MainActor
@Observable
final class AppEnvironment {
    static let shared = AppEnvironment()

    let preferences: AppPreferences
    let casStore: CASBlobStore
    let search: SearchRuntime
    let knowledge: KnowledgeRuntime
    let presetKnowledge: PresetKnowledgeStore
    let embeddingConfig: KnowledgeEmbeddingConfig
    let llm: LLMTransportRuntime
    let sync: CloudSyncRuntime
    private let injectedCoach: CoachRuntime?
    var coach: CoachRuntime { injectedCoach ?? .shared }
    let coachSpeech: CoachSpeechRuntime
    let draftStore: ChatDraftStore
    let sessionStore: ConversationSessionStore
    let chat: ChatRuntime
    let lockController: AppLockController
    let friendMemory: FriendMemoryStore
    let speech: SpeechService
    let pdfOCRQueue: BackgroundPDFOCRQueue
    let mcpServers: MCPServerStore
    let balanceStore: ProviderBalanceStore
    let rollingSummaries: RollingContextSummaryStore

    var searchIndexer: SearchIndexer { search.indexer }

    init(
        preferences: AppPreferences = .shared,
        casStore: CASBlobStore = .shared,
        search: SearchRuntime = .shared,
        knowledge: KnowledgeRuntime = .shared,
        presetKnowledge: PresetKnowledgeStore = .shared,
        embeddingConfig: KnowledgeEmbeddingConfig = .shared,
        llm: LLMTransportRuntime = .shared,
        sync: CloudSyncRuntime = .shared,
        coach: CoachRuntime? = nil,
        coachSpeech: CoachSpeechRuntime = .shared,
        draftStore: ChatDraftStore = .shared,
        sessionStore: ConversationSessionStore = .shared,
        chat: ChatRuntime? = nil,
        lockController: AppLockController = .shared,
        friendMemory: FriendMemoryStore = .shared,
        speech: SpeechService = .shared,
        pdfOCRQueue: BackgroundPDFOCRQueue = .shared,
        mcpServers: MCPServerStore = .shared,
        balanceStore: ProviderBalanceStore = .shared,
        rollingSummaries: RollingContextSummaryStore = .shared
    ) {
        self.preferences = preferences
        self.casStore = casStore
        self.search = search
        self.knowledge = knowledge
        self.presetKnowledge = presetKnowledge
        self.embeddingConfig = embeddingConfig
        self.llm = llm
        self.sync = sync
        self.injectedCoach = coach
        self.coachSpeech = coachSpeech
        self.draftStore = draftStore
        let resolvedSessions = chat?.sessions ?? sessionStore
        self.sessionStore = resolvedSessions
        self.chat = chat ?? ChatRuntime(
            sessionStore: resolvedSessions,
            searchIndexer: search.indexer,
            allowsLegacyRoundtableExecution: false
        )
        self.lockController = lockController
        self.friendMemory = friendMemory
        self.speech = speech
        self.pdfOCRQueue = pdfOCRQueue
        self.mcpServers = mcpServers
        self.balanceStore = balanceStore
        self.rollingSummaries = rollingSummaries
    }
}
