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
    let searchIndexer: SearchIndexer
    let webDAVSync: WebDAVAutoSyncCoordinator
    let draftStore: ChatDraftStore
    let sessionStore: ConversationSessionStore
    let chat: ChatRuntime
    let lockController: AppLockController

    init(
        preferences: AppPreferences = .shared,
        casStore: CASBlobStore = .shared,
        searchIndexer: SearchIndexer = .shared,
        webDAVSync: WebDAVAutoSyncCoordinator = .shared,
        draftStore: ChatDraftStore = .shared,
        sessionStore: ConversationSessionStore = .shared,
        chat: ChatRuntime? = nil,
        lockController: AppLockController = .shared
    ) {
        self.preferences = preferences
        self.casStore = casStore
        self.searchIndexer = searchIndexer
        self.webDAVSync = webDAVSync
        self.draftStore = draftStore
        let resolvedSessions = chat?.sessions ?? sessionStore
        self.sessionStore = resolvedSessions
        self.chat = chat ?? ChatRuntime(sessionStore: resolvedSessions)
        self.lockController = lockController
    }
}
