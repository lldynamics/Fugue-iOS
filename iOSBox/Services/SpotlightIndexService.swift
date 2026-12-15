import CoreSpotlight
import Foundation
import SwiftData
import UniformTypeIdentifiers
import FugueCore

@MainActor
final class SpotlightIndexService {
    static let shared = SpotlightIndexService()
    static let domainIdentifier = "com.iosbox.spotlight.conversations"
    /// Defaults to `false` (opt-in) so private chat snippets are never written to system-wide Spotlight
    /// unless the user explicitly enables it in Settings.
    static let enabledKey = "com.iosbox.spotlightIndexingEnabled.v1"
    static let persistedIdentifiersKey = "com.iosbox.spotlightPersistedIdentifiers.v1"
    private static let conversationIndexVersionKey = "com.iosbox.spotlightConversationIndexVersion"
    private static let pendingPurgeKey = "com.iosbox.spotlightPendingPurge"
    private static let pendingDeletesKey = "com.iosbox.spotlightPendingDeletes"
    private let conversationsAwaitingPurge = NSHashTable<Conversation>.weakObjects()
    private var purging = false
    private var indexWrites: Task<Void, Never>?
    private var purgeRetry: Task<Void, Never>?
    private var purgeRetrySeconds = 2
    private var deleting = false
    private let indexingAvailable: @MainActor () -> Bool
    private let purgeIndex: @MainActor () async throws -> Void
    var hasScheduledCleanupRetry: Bool { purgeRetry != nil }
    var hasPendingCleanup: Bool {
        defaults.bool(forKey: Self.pendingPurgeKey) || !(defaults.stringArray(forKey: Self.pendingDeletesKey) ?? []).isEmpty
    }
    private var removingPreviewRecords = false

    struct IndexedEntry: Equatable, Sendable {
        let identifier: String
        let title: String
        let contentDescription: String
        let keywords: [String]
    }

    private let defaults: UserDefaults
    private let preferences: AppPreferences?
    /// Recorded snapshot of indexed entries for verification and testing.
    private(set) var recentIndexedEntries: [String: IndexedEntry] = [:]
    /// Persisted identifier set across app restarts so unbookmarked items are reliably deleted.
    private(set) var persistedIdentifiers: Set<String>
    private(set) var lastDeletedIdentifiers: [String] = []
    private var entryOrder: [String] = []
    private static let maxCachedSnapshotEntries = 400
    private static let maxPersistedIdentifiers = 5000

    init(defaults: UserDefaults = .standard, preferences: AppPreferences? = nil,
         indexingAvailable: @escaping @MainActor () -> Bool = { CSSearchableIndex.isIndexingAvailable() },
         purgeIndex: @escaping @MainActor () async throws -> Void = { try await CSSearchableIndex.default().deleteAllSearchableItems() }) {
        self.defaults = defaults
        self.preferences = preferences
        self.indexingAvailable = indexingAvailable
        self.purgeIndex = purgeIndex
        let stored = defaults.stringArray(forKey: Self.persistedIdentifiersKey) ?? []
        self.persistedIdentifiers = Set(stored)
    }

    var isAppLockActive: Bool {
        (preferences ?? .shared).appLockEnabled
    }

    var isEnabled: Bool {
        defaults.bool(forKey: Self.enabledKey) && !isAppLockActive
    }

    var needsLegacyPreviewPurge: Bool {
        indexingAvailable() && defaults.integer(forKey: Self.conversationIndexVersionKey) < 1
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        handlePreferenceChange(enabled: enabled)
    }

    func handlePreferenceChange(enabled: Bool) {
        if !enabled || isAppLockActive {
            clearAllIndexedItems()
        } else {
            syncRecentConversations(in: AppRuntime.persistence.container.mainContext)
        }
    }

    func handleAppLockChange(lockEnabled: Bool, in context: ModelContext? = nil) {
        if lockEnabled {
            clearAllIndexedItems()
        } else if defaults.bool(forKey: Self.enabledKey), let context {
            syncRecentConversations(in: context)
        }
    }

    func clearAllIndexedItems() {
        conversationsAwaitingPurge.removeAllObjects()
        recentIndexedEntries.removeAll()
        entryOrder.removeAll()
        persistedIdentifiers.removeAll()
        defaults.removeObject(forKey: Self.persistedIdentifiersKey)
        defaults.set(true, forKey: Self.pendingPurgeKey)
        retryPurge()
    }

    private func retryPurge() {
        guard !purging else { return }
        guard indexingAvailable() else { scheduleCleanupRetry(); return }
        purgeRetry?.cancel()
        purgeRetry = nil
        purging = true
        Task { @MainActor [self] in
            defer { purging = false }
            do {
                await indexWrites?.value
                try await purgeIndex()
                defaults.removeObject(forKey: Self.pendingPurgeKey)
                defaults.removeObject(forKey: Self.pendingDeletesKey)
                purgeRetrySeconds = 2
                if isEnabled {
                    let waiting = conversationsAwaitingPurge.allObjects
                    conversationsAwaitingPurge.removeAllObjects()
                    syncRecentConversations(in: AppRuntime.persistence.container.mainContext)
                    for conversation in waiting where !conversation.isDeleted && conversation.modelContext != nil {
                        indexConversation(conversation)
                    }
                }
            } catch {
                scheduleCleanupRetry()
            }
        }
    }

    private func scheduleCleanupRetry() {
        guard purgeRetry == nil else { return }
        let delay = purgeRetrySeconds
        purgeRetrySeconds = min(delay * 2, 60)
        purgeRetry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.purgeRetry = nil
            if self.defaults.bool(forKey: Self.pendingPurgeKey) { self.retryPurge() }
            else { self.deleteIdentifiers([]) }
        }
    }

    private func enqueueIndexWrite(_ items: [CSSearchableItem]) {
        let previous = indexWrites
        indexWrites = Task { @MainActor in
            await previous?.value
            guard isEnabled, !defaults.bool(forKey: Self.pendingPurgeKey) else { return }
            try? await CSSearchableIndex.default().indexSearchableItems(items)
        }
    }

    private func deleteIdentifiers(_ ids: [String]) {
        let pending = Set(defaults.stringArray(forKey: Self.pendingDeletesKey) ?? []).union(ids)
        guard !pending.isEmpty else { return }
        defaults.set(Array(pending), forKey: Self.pendingDeletesKey)
        guard !deleting else { return }
        guard indexingAvailable() else { scheduleCleanupRetry(); return }
        deleting = true
        let previous = indexWrites
        indexWrites = Task { @MainActor in
            await previous?.value
            do {
                try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: Array(pending))
                let remaining = Set(defaults.stringArray(forKey: Self.pendingDeletesKey) ?? []).subtracting(pending)
                defaults.set(Array(remaining), forKey: Self.pendingDeletesKey)
                deleting = false
                if !remaining.isEmpty { deleteIdentifiers([]) }
            } catch { deleting = false; scheduleCleanupRetry() }
        }
    }

    func indexConversation(_ conversation: Conversation, changedMessages: [ChatMessage]? = nil) {
        if isAppLockActive {
            if !persistedIdentifiers.isEmpty || !recentIndexedEntries.isEmpty {
                clearAllIndexedItems()
            }
            return
        }
        guard isEnabled else { return }
        let (items, staleMessageKeys) = buildSearchableItems(for: conversation, changedMessages: changedMessages)
        if !staleMessageKeys.isEmpty {
            lastDeletedIdentifiers = staleMessageKeys
        }
        guard !items.isEmpty || !staleMessageKeys.isEmpty else { return }
        if defaults.bool(forKey: Self.pendingPurgeKey) {
            conversationsAwaitingPurge.add(conversation)
            retryPurge()
            return
        }
        deleteIdentifiers(staleMessageKeys)
        guard indexingAvailable() else { return }
        if !items.isEmpty {
            enqueueIndexWrite(items)
        }
    }

    func removeMessage(conversationID: UUID, messageID: UUID) {
        let key = Self.makeIdentifier(conversationID: conversationID, messageID: messageID)
        recentIndexedEntries.removeValue(forKey: key)
        entryOrder.removeAll { $0 == key }
        if persistedIdentifiers.remove(key) != nil {
            savePersistedIdentifiers()
        }
        lastDeletedIdentifiers = [key]
        deleteIdentifiers([key])
    }

    func removeConversation(id: UUID) {
        let prefix = "msg:\(id.uuidString):"
        let convKey = Self.makeIdentifier(conversationID: id, messageID: nil)
        let knownKeys = Set(recentIndexedEntries.keys).union(persistedIdentifiers)
        let matchingKeys = knownKeys.filter { $0 == convKey || $0.hasPrefix(prefix) }.sorted()
        for k in matchingKeys {
            recentIndexedEntries.removeValue(forKey: k)
            persistedIdentifiers.remove(k)
        }
        if !matchingKeys.isEmpty {
            savePersistedIdentifiers()
            lastDeletedIdentifiers = matchingKeys
        }
        entryOrder.removeAll { $0 == convKey || $0.hasPrefix(prefix) }
        deleteIdentifiers(Array(Set(matchingKeys).union([convKey])))
        guard indexingAvailable() else {
            defaults.set(true, forKey: Self.pendingPurgeKey)
            scheduleCleanupRetry()
            return
        }
        let previous = indexWrites
        indexWrites = Task { @MainActor in
            await previous?.value
            do {
                try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: ["\(Self.domainIdentifier).\(id.uuidString)"])
            } catch {
                self.defaults.set(true, forKey: Self.pendingPurgeKey)
                self.scheduleCleanupRetry()
            }
        }
    }

    func syncRecentConversations(in context: ModelContext, limit: Int = 80) {
        deleteIdentifiers([])
        if defaults.bool(forKey: Self.pendingPurgeKey) {
            retryPurge()
            return
        }
        if isAppLockActive {
            clearAllIndexedItems()
            return
        }
        if needsLegacyPreviewPurge {
            guard !removingPreviewRecords else { return }
            removingPreviewRecords = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.removingPreviewRecords = false }
                do {
                    try await Self.removeLegacyConversationEntries()
                    self.defaults.set(1, forKey: Self.conversationIndexVersionKey)
                    self.syncRecentConversations(in: context, limit: limit)
                } catch { return }
            }
            return
        }
        guard isEnabled else { return }
        var descriptor = FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = limit
        let recentList = (try? context.fetch(descriptor)) ?? []
        var seenConversationIDs = Set(recentList.map(\.id))
        var list = recentList

        // Also include older conversations (#81+) that contain bookmarked messages so bookmarks never disappear from Spotlight.
        let bookmarkedMessages = (try? context.fetch(
            FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.isBookmarked })
        )) ?? []
        for msg in bookmarkedMessages {
            guard msg.isBookmarked,
                  let conv = msg.conversation,
                  !conv.isDeleted,
                  seenConversationIDs.insert(conv.id).inserted else { continue }
            list.append(conv)
        }

        guard !list.isEmpty else { return }
        var batchItems: [CSSearchableItem] = []
        var staleKeys: [String] = []
        for conv in list {
            let (items, stale) = buildSearchableItems(for: conv, deferPersist: true)
            batchItems.append(contentsOf: items)
            staleKeys.append(contentsOf: stale)
        }
        savePersistedIdentifiers()
        if !staleKeys.isEmpty {
            lastDeletedIdentifiers = staleKeys
        }
        deleteIdentifiers(staleKeys)
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        if !batchItems.isEmpty {
            enqueueIndexWrite(batchItems)
        }
    }

    private static func removeLegacyConversationEntries() async throws {
        // Deleting a domain also removes its child domains, including bookmarked messages.
        let query = CSSearchQuery(queryString: "title == '*'", queryContext: CSSearchQueryContext())
        var conversationKeys: [String] = []
        for try await result in query.results {
            let key = result.item.uniqueIdentifier
            if let route = parseIdentifier(key), route.messageID == nil {
                conversationKeys.append(key)
            }
        }
        let index = CSSearchableIndex.default()
        for start in stride(from: 0, to: conversationKeys.count, by: 256) {
            let batch = conversationKeys[start..<min(start + 256, conversationKeys.count)]
            try await index.deleteSearchableItems(withIdentifiers: Array(batch))
        }
    }

    private func buildSearchableItems(for conversation: Conversation, changedMessages: [ChatMessage]? = nil, deferPersist: Bool = false) -> (items: [CSSearchableItem], staleMessageKeys: [String]) {
        guard !conversation.isDeleted else { return ([], []) }
        let convID = conversation.id.uuidString
        var keywords: [String] = ["AI", "夜奔", "Fugue"]
        if let model = conversation.primaryTarget?.modelDisplayName, !model.isEmpty {
            keywords.append(model)
        }
        if let tag = conversation.folderTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            keywords.append(tag)
        }

        var searchableItems: [CSSearchableItem] = []

        // 1. Index the conversation itself
        let convIdentifier = Self.makeIdentifier(conversationID: conversation.id, messageID: nil)
        let convEntry = IndexedEntry(
            identifier: convIdentifier,
            title: "\(conversation.assistantEmoji) \(conversation.title)",
            contentDescription: "",
            keywords: keywords
        )
        recordSnapshot(convEntry)

        let convAttr = CSSearchableItemAttributeSet(contentType: .text)
        convAttr.title = convEntry.title
        convAttr.keywords = convEntry.keywords
        convAttr.contentModificationDate = conversation.updatedAt
        searchableItems.append(CSSearchableItem(
            uniqueIdentifier: convIdentifier,
            domainIdentifier: Self.domainIdentifier,
            attributeSet: convAttr
        ))

        // 2. Index bookmarked highlight answers inside the conversation for direct deep-linking
        var activeBookmarkKeys = Set<String>()
        for msg in changedMessages ?? conversation.messages where msg.isBookmarked && !msg.content.isEmpty {
            let msgIdentifier = Self.makeIdentifier(conversationID: conversation.id, messageID: msg.id)
            activeBookmarkKeys.insert(msgIdentifier)
            let speakerLabel = msg.modelDisplayName
            let titlePrefix = speakerLabel.isEmpty ? conversation.title : "\(conversation.title) · \(speakerLabel)"
            let snippet = String(msg.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
            let msgEntry = IndexedEntry(
                identifier: msgIdentifier,
                title: "⭐️ \(titlePrefix)",
                contentDescription: snippet,
                keywords: keywords + [String(localized: "收藏")]
            )
            recordSnapshot(msgEntry)

            let msgAttr = CSSearchableItemAttributeSet(contentType: .text)
            msgAttr.title = msgEntry.title
            msgAttr.contentDescription = msgEntry.contentDescription
            msgAttr.keywords = msgEntry.keywords
            msgAttr.contentModificationDate = msg.createdAt
            searchableItems.append(CSSearchableItem(
                uniqueIdentifier: msgIdentifier,
                domainIdentifier: "\(Self.domainIdentifier).\(convID)",
                attributeSet: msgAttr
            ))
        }

        // Prune previously indexed message bookmarks that were un-bookmarked or deleted (including across restarts)
        let prefix = "msg:\(convID):"
        let knownKeys: Set<String>
        if let changedMessages {
            knownKeys = Set(changedMessages.map { Self.makeIdentifier(conversationID: conversation.id, messageID: $0.id) })
                .intersection(persistedIdentifiers)
        } else {
            knownKeys = Set(recentIndexedEntries.keys).union(persistedIdentifiers)
        }
        let staleKeys = knownKeys.filter { $0.hasPrefix(prefix) && !activeBookmarkKeys.contains($0) }.sorted()
        for stale in staleKeys {
            recentIndexedEntries.removeValue(forKey: stale)
            persistedIdentifiers.remove(stale)
        }
        if !staleKeys.isEmpty {
            let staleSet = Set(staleKeys)
            entryOrder.removeAll { staleSet.contains($0) }
        }
        if !deferPersist {
            savePersistedIdentifiers()
        }

        return (searchableItems, staleKeys)
    }

    private func recordSnapshot(_ entry: IndexedEntry) {
        if recentIndexedEntries[entry.identifier] == nil {
            entryOrder.append(entry.identifier)
        }
        recentIndexedEntries[entry.identifier] = entry
        persistedIdentifiers.insert(entry.identifier)
        while entryOrder.count > Self.maxCachedSnapshotEntries {
            let oldest = entryOrder.removeFirst()
            recentIndexedEntries.removeValue(forKey: oldest)
        }
    }

    private func savePersistedIdentifiers() {
        var ordered = persistedIdentifiers.sorted()
        if ordered.count > Self.maxPersistedIdentifiers {
            let msgKeys = ordered.filter { $0.hasPrefix("msg:") }
            let convKeys = ordered.filter { !$0.hasPrefix("msg:") }
            ordered = Array((msgKeys + convKeys).prefix(Self.maxPersistedIdentifiers))
            persistedIdentifiers = Set(ordered)
        }
        defaults.set(ordered, forKey: Self.persistedIdentifiersKey)
    }

    nonisolated static func makeIdentifier(conversationID: UUID, messageID: UUID?) -> String {
        if let messageID {
            return "msg:\(conversationID.uuidString):\(messageID.uuidString)"
        }
        return "conv:\(conversationID.uuidString)"
    }

    nonisolated static func parseIdentifier(_ raw: String) -> (conversationID: UUID, messageID: UUID?)? {
        let parts = raw.split(separator: ":")
        if parts.count == 2, parts[0] == "conv", let convID = UUID(uuidString: String(parts[1])) {
            return (convID, nil)
        }
        if parts.count == 3, parts[0] == "msg",
           let convID = UUID(uuidString: String(parts[1])),
           let msgID = UUID(uuidString: String(parts[2])) {
            return (convID, msgID)
        }
        return nil
    }
}
