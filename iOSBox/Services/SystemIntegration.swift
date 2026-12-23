import CryptoKit
import Foundation
import SwiftData
import Observation
import UIKit
import FugueCore
import FugueExtensionShared

@MainActor
@Observable
final class AppRuntime {
    static let shared = AppRuntime(store: PersistenceController.makeContainer())
    private(set) var store: PersistenceController.Result
    @ObservationIgnored private var workspaceObserversActive = false
    @ObservationIgnored private var mainContextSaveObserver: NSObjectProtocol?

    init(store: PersistenceController.Result) { self.store = store }

    func startWorkspaceObservers() {
        workspaceObserversActive = true
        attachCurrentStoreObservers()
    }

    private func attachCurrentStoreObservers() {
        if let observer = mainContextSaveObserver {
            NotificationCenter.default.removeObserver(observer)
            mainContextSaveObserver = nil
        }
        let container = store.container
        Task { await SearchIndexer.shared.attach(container: container) }
        guard !container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        mainContextSaveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: container.mainContext,
            queue: nil
        ) { _ in
            // Execute synchronously on main thread so saves inside `withRemoteMergeSuppressed`
            // are suppressed instead of escaping onto a later MainActor turn.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    CloudSyncRuntime.shared.markLocalDataChanged()
                }
            } else {
                Task { @MainActor in
                    CloudSyncRuntime.shared.markLocalDataChanged()
                }
            }
        }
    }

    // Intents may run after unlock, before a scene has received its activation notification.
    static var persistence: PersistenceController.Result {
        shared.retryStorageIfAvailable()
        return shared.store
    }

    func retryStorageIfAvailable() {
        retryStorageIfAvailable(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable) {
            PersistenceController.makeContainer()
        }
    }

    func retryStorageIfAvailable(protectedDataAvailable: Bool, open: () -> PersistenceController.Result) {
        guard protectedDataAvailable, !PersistenceController.canCommitUserData(in: store.container.mainContext) else { return }
        let next = open()
        if PersistenceController.canCommitUserData(in: next.container.mainContext) || next.startupNotice != store.startupNotice {
            store = next
            if workspaceObserversActive {
                attachCurrentStoreObservers()
            }
        }
    }
}

struct ChatToolLaunchRequest: Equatable {
    enum Tool: Equatable {
        case voiceNote
        case scanDocument
    }

    let id = UUID()
    let conversationID: UUID
    let tool: Tool
}

struct ProjectLocation: Identifiable, Hashable {
    let projectID: UUID
    var taskID: UUID?
    var id: Self { self }
}

@MainActor @Observable
final class SystemEntryRouter {
    static let shared = SystemEntryRouter()
    var conversationID: UUID?
    var messageID: UUID?
    var projectLocation: ProjectLocation?
    var openOriginalForChatID: UUID?
    var pendingQuickAction: QuickEntryAction?
    var externalQuickActionForConfirmation: QuickEntryAction?
    var pendingChatToolRequest: ChatToolLaunchRequest?
    private(set) var isLocked = false

    @ObservationIgnored private var deferredURL: URL?
    @ObservationIgnored private var deferredSpotlight: (conversationID: UUID, messageID: UUID?)?
    @ObservationIgnored private var deferredInboxDrain = false

    func setLocked(_ locked: Bool, inbox: QuickEntryInbox = .shared) {
        isLocked = locked
        guard !locked else {
            externalQuickActionForConfirmation = nil
            return
        }
        if let url = deferredURL {
            deferredURL = nil
            _ = route(url)
        }
        if let spotlight = deferredSpotlight {
            deferredSpotlight = nil
            routeSpotlight(conversationID: spotlight.conversationID, messageID: spotlight.messageID)
        }
        if deferredInboxDrain {
            deferredInboxDrain = false
            drainPendingInbox(from: inbox)
        }
    }

    func clearDeferredEntries() {
        deferredURL = nil
        deferredSpotlight = nil
        deferredInboxDrain = false
    }

    @discardableResult
    func route(_ url: URL) -> Bool {
        guard let link = SystemDeepLink.parse(url) else { return false }
        if isLocked {
            deferredURL = url
            deferredSpotlight = nil
            return true
        }
        switch link {
        case .projectTask(let project, let task):
            messageID = nil
            conversationID = nil
            projectLocation = ProjectLocation(projectID: project, taskID: task)
        case .meetingSource(let chat, let message):
            routeSpotlight(conversationID: chat, messageID: message)
        case .conversation(let id):
            projectLocation = nil
            messageID = nil
            conversationID = id
        case .action(let action):
            projectLocation = nil
            if action == .bookmarks {
                pendingQuickAction = action
            } else {
                externalQuickActionForConfirmation = action
            }
        }
        return true
    }

    func routeSpotlight(conversationID: UUID, messageID: UUID?) {
        if isLocked {
            deferredSpotlight = (conversationID, messageID)
            deferredURL = nil
            return
        }
        projectLocation = nil
        self.messageID = messageID
        self.conversationID = conversationID
    }

    func drainPendingInbox(from inbox: QuickEntryInbox = .shared) {
        if isLocked {
            deferredInboxDrain = true
            return
        }
        if let action = inbox.consume() {
            pendingQuickAction = action
        }
    }
}

@MainActor @Observable
final class SystemIntegration {
    static let shared = SystemIntegration()
    var error: String?
    private let defaults: UserDefaults
    private static let legacyEnabledKey = "systemShareProviderIDs"
    private static let destinationsKey = "systemShareProviderDestinations"
    @ObservationIgnored private var lastPublishedDigest: String?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var destinationGrants: [String: String] {
        (defaults.dictionary(forKey: Self.destinationsKey) as? [String: String]) ?? [:]
    }

    func isEnabled(_ provider: ProviderConfig) -> Bool {
        destinationGrants[provider.credentialID.uuidString] == Self.destinationDigest(for: provider)
    }

    static func destinationDigest(for provider: ProviderConfig) -> String {
        destinationDigest(protocolType: provider.protocolType, baseURL: provider.baseURL)
    }

    private static func destinationDigest(protocolType: APIProtocolType, baseURL: String) -> String {
        let identity = [protocolType.rawValue, baseURL.trimmingCharacters(in: .whitespacesAndNewlines)]
        let data = (try? JSONEncoder().encode(identity)) ?? Data()
        return SHA256.hash(data: data).lowercaseHexString()
    }

    func setEnabled(_ enabled: Bool, provider: ProviderConfig, context: ModelContext) throws {
        guard enabled else {
            try revokeProviderGrant(providerID: provider.id, credentialID: provider.credentialID)
            return
        }
        guard PersistenceController.canCommitUserData(in: context) else { throw SystemEntryError.storage }
        try context.save()
        setProviderGrant(Self.destinationDigest(for: provider), providerID: provider.id, credentialID: provider.credentialID)
        try publish(context: context, force: true)
    }

    private func setProviderGrant(_ destination: String?, providerID: UUID, credentialID: UUID) {
        var grants = destinationGrants
        var legacyIDs = Set(defaults.stringArray(forKey: Self.legacyEnabledKey) ?? [])
        legacyIDs.remove(credentialID.uuidString)
        legacyIDs.remove(providerID.uuidString)
        defaults.set(Array(legacyIDs), forKey: Self.legacyEnabledKey)
        grants[credentialID.uuidString] = destination
        if destination == nil { grants.removeValue(forKey: providerID.uuidString) }
        defaults.set(grants, forKey: Self.destinationsKey)
    }

    private func revokeProviderGrant(providerID: UUID, credentialID: UUID) throws {
        // Revocation works from stable IDs, even after the provider has been deleted.
        setProviderGrant(nil, providerID: providerID, credentialID: credentialID)
        lastPublishedDigest = nil
        let store = try SystemEntryStore()
        let previous = try store.models()
        let removed = previous.filter { $0.target.providerID == providerID }
        try Self.revoke(removed, keeping: previous.filter { $0.target.providerID != providerID },
                        save: store.saveModels, delete: SharedConnectionKeychain().delete)
    }

    func deleteProvider(
        _ provider: ProviderConfig, in context: ModelContext,
        tombstones: SyncTombstoneStore = .shared,
        commitDeletion: (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> UUID {
        guard provider.modelContext === context, !provider.isDeleted,
              PersistenceController.canCommitUserData(in: context) else { throw SystemEntryError.storage }
        let providerID = provider.id
        let credentialID = provider.credentialID
        let headerIDs = provider.customHeaders.filter(\.isSecret).map(\.id)

        if context.hasChanges { try context.save() }
        do {
            try PendingSyncDeletions.stage(kind: .provider, id: providerID, in: context)
            if let activation = try PendingProviderActivation.find(providerID, in: context) { context.delete(activation) }
            context.delete(provider)
            try commitDeletion(context)
        } catch {
            context.rollback()
            throw error
        }

        ProviderConfig.deleteSecrets(providerID: providerID, credentialID: credentialID, secretHeaderIDs: headerIDs)
        if context.container.configurations.contains(where: { !$0.isStoredInMemoryOnly }) {
            try? PendingSyncDeletions.flush(in: context.container, to: tombstones)
        }
        do { try revokeProviderGrant(providerID: providerID, credentialID: credentialID) }
        catch { self.error = error.localizedDescription }
        return providerID
    }

    static func revoke(_ removed: [SharedModelEntry], keeping retained: [SharedModelEntry],
                       save: ([SharedModelEntry]) throws -> Void, delete: (UUID) -> Void) throws {
        guard !removed.isEmpty else { return }
        let revokedIDs = Set(removed.map(\.connectionID)).subtracting(retained.map(\.connectionID))
        defer { revokedIDs.forEach(delete) }
        try save(retained)
    }

    func refresh(context: ModelContext) {
        // Recovery mode cannot supply an authoritative list of enabled providers.
        guard PersistenceController.canCommitUserData(in: context) else { return }
        do { try publish(context: context); error = nil } catch { self.error = error.localizedDescription }
    }

    static func publishableProviders(_ providers: [ProviderConfig], optedIn: (ProviderConfig) -> Bool) -> [ProviderConfig] {
        providers.filter { optedIn($0) && $0.isReadyForChat }
    }

    func publish(context: ModelContext, force: Bool = false) throws {
        let providers = try context.fetch(FetchDescriptor<ProviderConfig>(sortBy: [SortDescriptor(\.sortOrder)]))
        let store: SystemEntryStore
        do { store = try SystemEntryStore() } catch {
            if !providers.contains(where: isEnabled) { return }
            throw error
        }
        let previous = try store.models()
        let keychain = SharedConnectionKeychain()
        let legacyIDs = Set(defaults.stringArray(forKey: Self.legacyEnabledKey) ?? [])
        var grants = destinationGrants
        // Migrate an old grant only when its published connection proves the approved destination.
        for provider in providers where provider.credentialID == provider.id && legacyIDs.contains(provider.id.uuidString) {
            let key = provider.credentialID.uuidString
            let digest = Self.destinationDigest(for: provider)
            if grants[key] == nil, let entry = previous.first(where: { $0.target.providerID == provider.id }),
               let connection = try? keychain.load(id: entry.connectionID),
               digest == Self.destinationDigest(protocolType: entry.target.protocolType, baseURL: connection.baseURL) {
                grants[key] = digest
            }
        }
        let currentGrants = providers.reduce(into: [String: String]()) { retained, provider in
            let key = provider.credentialID.uuidString
            if grants[key] == Self.destinationDigest(for: provider) { retained[key] = grants[key] }
        }
        if currentGrants != destinationGrants { defaults.set(currentGrants, forKey: Self.destinationsKey) }
        if !legacyIDs.isEmpty { defaults.removeObject(forKey: Self.legacyEnabledKey) }
        let allowed = Self.publishableProviders(providers, optedIn: { currentGrants[$0.credentialID.uuidString] != nil })
        guard !allowed.isEmpty || !previous.isEmpty else {
            lastPublishedDigest = ""
            return
        }

        let currentDigest = Self.publishDigest(for: allowed)
        let allowedProviderIDs = Set(allowed.map(\.id))
        let previousProviderIDs = Set(previous.map(\.target.providerID))
        if !force, lastPublishedDigest == currentDigest, previousProviderIDs == allowedProviderIDs {
            return
        }

        // If any previously authorized provider was disabled or revoked, revoke its credentials first
        // so a failed subsequent write can never leave a revoked provider accessible.
        let allowedTargets = Set(allowed.flatMap { provider in provider.enabledModels.map { provider.makeTarget(for: $0).id } })
        let revokedConnections = Set(previous.filter { !allowedTargets.contains($0.target.id) }.map(\.connectionID))
        // Sibling models share one keychain record. Rotate the whole connection when a model is revoked.
        let removedEntries = previous.filter { revokedConnections.contains($0.connectionID) }
        let retainedPrevious = previous.filter { !revokedConnections.contains($0.connectionID) }
        if !removedEntries.isEmpty {
            try Self.revoke(removedEntries, keeping: retainedPrevious, save: store.saveModels, delete: keychain.delete)
        }

        if allowed.isEmpty {
            keychain.sweep(retaining: [])
            lastPublishedDigest = ""
            return
        }

        // Publish new connections before atomically swapping models.json so the Share Extension never
        // observes an empty manifest window during a routine foreground refresh.
        var newIDs: [UUID] = []
        do {
            var entries: [SharedModelEntry] = []
            for provider in allowed {
                let id = UUID()
                try keychain.save(Self.connection(provider), id: id)
                newIDs.append(id)
                entries += provider.enabledModels.map {
                    SharedModelEntry(target: provider.makeTarget(for: $0), spec: $0, connectionID: id)
                }
            }
            try store.saveModels(entries)
            let activeSet = Set(newIDs)
            let oldRetainedIDs = Set(retainedPrevious.map(\.connectionID)).subtracting(activeSet)
            oldRetainedIDs.forEach(keychain.delete)
            keychain.sweep(retaining: activeSet)
            lastPublishedDigest = currentDigest
        } catch {
            newIDs.forEach { keychain.delete(id: $0) }
            throw error
        }
    }

    static func publishDigest(for providers: [ProviderConfig]) -> String {
        var hasher = SHA256()
        for provider in providers {
            let conn = connection(provider)
            hasher.update(data: Data(provider.id.uuidString.utf8))
            hasher.update(data: Data(provider.name.utf8))
            hasher.update(data: Data(provider.protocolRaw.utf8))
            hasher.update(data: Data(provider.accentHex.utf8))
            hasher.update(data: Data(conn.baseURL.utf8))
            hasher.update(data: Data(conn.apiKey.utf8))
            if let extras = conn.extraAPIKeys {
                for key in extras { hasher.update(data: Data(key.utf8)) }
            }
            if let timeout = conn.idleTimeoutSeconds {
                hasher.update(data: Data(String(timeout).utf8))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let headersData = try? encoder.encode(conn.headers) {
                hasher.update(data: headersData)
            }
            hasher.update(data: provider.modelsData)
        }
        return hasher.finalize().lowercaseHexString()
    }

    static func connection(_ provider: ProviderConfig) -> SharedConnection {
        let extras = provider.extraAPIKeys
        let timeout = provider.idleTimeoutSeconds
        return SharedConnection(
            baseURL: provider.baseURL,
            apiKey: provider.apiKey,
            extraAPIKeys: extras.isEmpty ? nil : extras,
            idleTimeoutSeconds: timeout > 0 ? timeout : nil,
            headers: provider.resolvedCustomHeaders
        )
    }

    static func fingerprint(_ providers: [ProviderConfig]) -> [String] {
        providers.map {
            [$0.id.uuidString, $0.name, $0.baseURL, $0.protocolRaw, String($0.isEnabled),
             String($0.idleTimeoutSeconds),
             $0.modelsData.base64EncodedString(), $0.headersData.base64EncodedString()].joined(separator: "|")
        }
    }
}

enum ExternalReceiptImporter {
    @MainActor @discardableResult
    static func importReceipt(_ receipt: ExternalRunReceipt, context: ModelContext) throws -> UUID? {
        guard !receipt.isRunning else { return nil }
        guard !receipt.records.isEmpty, receipt.userMessageID != receipt.answerMessageID,
              Set(receipt.records.map(\.id)).count == receipt.records.count,
              receipt.records.allSatisfy({ $0.conversationID == receipt.id && $0.messageID == receipt.answerMessageID }) else {
            throw SystemEntryError.importFailed
        }
        let id = receipt.id
        guard try !PendingConversationDeletion.contains(id, in: context),
              try SyncTombstoneStore.shared.readableMap()[SyncTombstoneKey(kind: .conversation, id: id)] == nil else { return nil }
        var conversations = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        conversations.fetchLimit = 1
        if try context.fetch(conversations).first != nil { try context.save(); return id }
        // A receipt left behind after successful import must not recreate a deleted chat.
        let requestIDs = Set(receipt.records.map(\.id))
        let existingRecords = try context.fetch(
            FetchDescriptor<RequestRecord>(predicate: #Predicate { $0.conversationID == id })
        )
        guard !existingRecords.contains(where: { requestIDs.contains($0.id) }) else { return nil }
        let conversation = Conversation(id: id, title: receipt.title, systemPrompt: ReadingInput.systemPrompt,
                                        useCustomTemperature: false, primaryTarget: receipt.target)
        conversation.createdAt = receipt.createdAt
        conversation.updatedAt = receipt.updatedAt
        let user = ChatMessage(id: receipt.userMessageID, role: .user, content: receipt.prompt,
                               attachments: receipt.attachments ?? [],
                               sortIndex: 1, createdAt: receipt.createdAt)
        let answer = ChatMessage(id: receipt.answerMessageID, role: .assistant, content: receipt.answer,
                                 reasoningContent: receipt.reasoning, target: receipt.target,
                                 sortIndex: 2, createdAt: receipt.createdAt.addingTimeInterval(0.001))
        answer.errorMessage = receipt.error
        answer.finishReason = receipt.finishReason
        context.insert(conversation)
        for message in [user, answer] {
            message.conversation = conversation
            context.insert(message)
        }
        conversation.messages = [user, answer]
        for snapshot in receipt.records {
            let record = RequestRecord(snapshot: snapshot)
            context.insert(record)
            answer.latestRequest = record
        }
        answer.promptTokens = answer.latestRequest?.promptTokens
        answer.completionTokens = answer.latestRequest?.completionTokens
        answer.cachedTokens = answer.latestRequest?.cachedTokens
        answer.latencyMs = answer.latestRequest?.durationMs
        try context.save()
        return id
    }

    @MainActor
    static func importDraft(_ entry: SharedDraftEntry, context: ModelContext, drafts: ChatDraftStore,
                            tombstones: SyncTombstoneStore = .shared) throws {
        let id = entry.id
        guard try !PendingConversationDeletion.contains(id, in: context),
              try tombstones.readableMap()[SyncTombstoneKey(kind: .conversation, id: id)] == nil else { return }
        var lookup = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        lookup.fetchLimit = 1
        guard try context.fetch(lookup).isEmpty else { return }
        try AttachmentProcessor.validate(entry.attachments)
        let cleanedTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let chat = Conversation(
            id: id,
            title: cleanedTitle.isEmpty ? String(localized: "分享草稿") : cleanedTitle
        )
        chat.createdAt = entry.createdAt
        chat.updatedAt = entry.createdAt
        try drafts.save(ChatDraft(text: entry.text, attachments: entry.attachments), for: id)
        context.insert(chat)
        do { try context.save() }
        catch {
            context.delete(chat)
            throw error
        }
    }

    @MainActor
    static func drain(_ store: SystemEntryStore, context: ModelContext) throws {
        let configurations = context.container.configurations
        guard PersistenceController.canCommitUserData(in: context) else { return }
        let durable = configurations.allSatisfy { !$0.isStoredInMemoryOnly }
        var failed = false
        for url in try store.receiptFiles() {
            do {
                try autoreleasepool {
                    guard let receipt = try store.readReceipt(url) else { return }
                    _ = try importReceipt(receipt, context: context)
                    if durable { try FileManager.default.removeItem(at: url) }
                }
            } catch { failed = true }
        }
        for url in try store.draftFiles() {
            do {
                try autoreleasepool {
                    let entry = try store.readDraft(url)
                    try importDraft(entry, context: context, drafts: .shared)
                }
                if durable { store.removeDraftFiles(for: url) }
            } catch { failed = true }
        }
        if durable { store.sweepOrphanedDraftBlobs() }
        if failed { throw SystemEntryError.importFailed }
    }
}
