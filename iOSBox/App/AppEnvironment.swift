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
    let coach: CoachRuntime
    let coachSpeech: CoachSpeechRuntime
    let draftStore: ChatDraftStore
    let sessionStore: ConversationSessionStore
    let chat: ChatRuntime
    let lockController: AppLockController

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
        coach: CoachRuntime = .shared,
        coachSpeech: CoachSpeechRuntime = .shared,
        draftStore: ChatDraftStore = .shared,
        sessionStore: ConversationSessionStore = .shared,
        chat: ChatRuntime? = nil,
        lockController: AppLockController = .shared
    ) {
        self.preferences = preferences
        self.casStore = casStore
        self.search = search
        self.knowledge = knowledge
        self.presetKnowledge = presetKnowledge
        self.embeddingConfig = embeddingConfig
        self.llm = llm
        self.sync = sync
        self.coach = coach
        self.coachSpeech = coachSpeech
        self.draftStore = draftStore
        let resolvedSessions = chat?.sessions ?? sessionStore
        self.sessionStore = resolvedSessions
        self.chat = chat ?? ChatRuntime(
            sessionStore: resolvedSessions,
            searchIndexer: search.indexer
        )
        self.lockController = lockController
    }
}
