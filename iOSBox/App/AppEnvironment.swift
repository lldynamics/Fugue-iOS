import Foundation
import FugueCore
import FuguePersistence
import Observation

/// Central dependency injection container uniting app-wide services for Phase 3/4 views.
@MainActor
@Observable
final class AppEnvironment {
    static let shared = AppEnvironment()

    let preferences: AppPreferences
    let casStore: CASBlobStore
    let usageSummaryStore: UsageSummaryStore
    let searchIndexer: SearchIndexer
    let webDAVSync: WebDAVAutoSyncCoordinator
    let draftStore: ChatDraftStore
    let sessionStore: ConversationSessionStore
    let chatEngine: ChatEngine
    let lockController: AppLockController

    init(
        preferences: AppPreferences = .shared,
        casStore: CASBlobStore = .shared,
        usageSummaryStore: UsageSummaryStore = .shared,
        searchIndexer: SearchIndexer = .shared,
        webDAVSync: WebDAVAutoSyncCoordinator = .shared,
        draftStore: ChatDraftStore = .shared,
        sessionStore: ConversationSessionStore = .shared,
        chatEngine: ChatEngine = .shared,
        lockController: AppLockController = .shared
    ) {
        self.preferences = preferences
        self.casStore = casStore
        self.usageSummaryStore = usageSummaryStore
        self.searchIndexer = searchIndexer
        self.webDAVSync = webDAVSync
        self.draftStore = draftStore
        self.sessionStore = sessionStore
        self.chatEngine = chatEngine
        self.lockController = lockController
    }
}
