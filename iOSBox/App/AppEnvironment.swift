import Foundation
import FugueCore
import FuguePersistence
import Observation

/// Central dependency injection container uniting app-wide services.
/// Heavy disk/Keychain-backed singletons are resolved lazily on first use so cold launch
/// does not perform synchronous file or Keychain I/O during initial SwiftUI scene creation.
@MainActor
@Observable
final class AppEnvironment {
    static let shared = AppEnvironment()

    let preferences: AppPreferences
    let lockController: AppLockController
    let draftStore: ChatDraftStore
    let sessionStore: ConversationSessionStore

    @ObservationIgnored private let injectedCASStore: CASBlobStore?
    @ObservationIgnored private let injectedSearch: SearchRuntime?
    @ObservationIgnored private let injectedKnowledge: KnowledgeRuntime?
    @ObservationIgnored private let injectedPresetKnowledge: PresetKnowledgeStore?
    @ObservationIgnored private let injectedMemoryCollections: MemoryCollectionStore?
    @ObservationIgnored private let injectedSync: CloudSyncRuntime?
    @ObservationIgnored private let injectedCoach: CoachRuntime?
    @ObservationIgnored private let injectedCoachSpeech: CoachSpeechRuntime?
    @ObservationIgnored private let injectedFriendMemory: FriendMemoryStore?
    @ObservationIgnored private let injectedSpeech: SpeechService?
    @ObservationIgnored private let injectedRollingSummaries: RollingContextSummaryStore?
    @ObservationIgnored private var resolvedChat: ChatRuntime?

    var casStore: CASBlobStore { injectedCASStore ?? .shared }
    var search: SearchRuntime { injectedSearch ?? .shared }
    var knowledge: KnowledgeRuntime { injectedKnowledge ?? .shared }
    var presetKnowledge: PresetKnowledgeStore { injectedPresetKnowledge ?? .shared }
    var memoryCollections: MemoryCollectionStore { injectedMemoryCollections ?? .shared }
    var sync: CloudSyncRuntime { injectedSync ?? .shared }
    var coach: CoachRuntime { injectedCoach ?? .shared }
    var coachSpeech: CoachSpeechRuntime { injectedCoachSpeech ?? .shared }
    var friendMemory: FriendMemoryStore { injectedFriendMemory ?? .shared }
    var speech: SpeechService { injectedSpeech ?? .shared }
    var rollingSummaries: RollingContextSummaryStore { injectedRollingSummaries ?? .shared }

    var chat: ChatRuntime {
        if let resolvedChat { return resolvedChat }
        let created = ChatRuntime(
            sessionStore: sessionStore,
            friendMemoryStore: friendMemory,
            rollingSummaryStore: rollingSummaries,
            searchIndexer: search.indexer
        )
        resolvedChat = created
        return created
    }

    init(
        preferences: AppPreferences = .shared,
        casStore: CASBlobStore? = nil,
        search: SearchRuntime? = nil,
        knowledge: KnowledgeRuntime? = nil,
        presetKnowledge: PresetKnowledgeStore? = nil,
        memoryCollections: MemoryCollectionStore? = nil,
        sync: CloudSyncRuntime? = nil,
        coach: CoachRuntime? = nil,
        coachSpeech: CoachSpeechRuntime? = nil,
        draftStore: ChatDraftStore = .shared,
        sessionStore: ConversationSessionStore = .shared,
        chat: ChatRuntime? = nil,
        lockController: AppLockController = .shared,
        friendMemory: FriendMemoryStore? = nil,
        speech: SpeechService? = nil,
        rollingSummaries: RollingContextSummaryStore? = nil
    ) {
        self.preferences = preferences
        self.injectedCASStore = casStore
        self.injectedSearch = search
        self.injectedKnowledge = knowledge
        self.injectedPresetKnowledge = presetKnowledge
        self.injectedMemoryCollections = memoryCollections
        self.injectedSync = sync
        self.injectedCoach = coach
        self.injectedCoachSpeech = coachSpeech
        self.draftStore = draftStore
        self.sessionStore = chat?.sessions ?? sessionStore
        self.resolvedChat = chat
        self.lockController = lockController
        self.injectedFriendMemory = friendMemory
        self.injectedSpeech = speech
        self.injectedRollingSummaries = rollingSummaries
    }
}
