import Foundation
import SwiftData
import WidgetKit
import FugueExtensionShared

@MainActor
final class WidgetSnapshotService {
    static let shared = WidgetSnapshotService()
    static let showRecentTitlesKey = WidgetSnapshotStore.recentTitlesKey

    private struct BookmarkProbe: Decodable {
        let isBookmarked: Bool?
    }

    nonisolated private static let bookmarkedTrueMarker = Data("\"isBookmarked\":true".utf8)
    nonisolated private static let bookmarkedSpacedTrueMarker = Data("\"isBookmarked\" : true".utf8)

    private var lastSyncedSnapshot: WidgetSnapshot?

    var showsRecentTitles: Bool {
        UserDefaults.standard.bool(forKey: Self.showRecentTitlesKey) && !AppPreferences.shared.appLockEnabled
    }

    nonisolated static func isBookmarkedMetadataPayload(_ raw: Data?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        guard raw.range(of: bookmarkedTrueMarker) != nil || raw.range(of: bookmarkedSpacedTrueMarker) != nil else {
            return false
        }
        if let probe = try? JSONDecoder().decode(BookmarkProbe.self, from: raw) {
            return probe.isBookmarked == true
        }
        return false
    }

    static func makeSnapshot(
        conversations: [Conversation],
        providers: [ProviderConfig],
        bookmarkedCount: Int,
        showsRecentTitles: Bool,
        appLockEnabled: Bool? = nil,
        now: Date = Date()
    ) -> WidgetSnapshot {
        let readyCount = ProviderConfig.readyTargets(in: providers).count
        let isAppLocked = appLockEnabled ?? AppPreferences.shared.appLockEnabled
        let effectiveShowRecent = showsRecentTitles && !isAppLocked
        let recent: [WidgetRecentConversation]
        if effectiveShowRecent {
            let sorted = conversations
                .filter { !$0.isDeleted && !$0.messages.isEmpty }
                .sorted { lhs, rhs in
                    if lhs.isPinned != rhs.isPinned {
                        return lhs.isPinned && !rhs.isPinned
                    }
                    return lhs.updatedAt > rhs.updatedAt
                }
            recent = sorted.prefix(5).map { conv in
                WidgetRecentConversation(
                    id: conv.id,
                    title: conv.title,
                    updatedAt: conv.updatedAt,
                    isPinned: conv.isPinned
                )
            }
        } else {
            recent = []
        }
        return WidgetSnapshot(
            updatedAt: now,
            readyModelCount: readyCount,
            bookmarkedCount: isAppLocked ? 0 : max(0, bookmarkedCount),
            showRecentTitles: effectiveShowRecent,
            recentConversations: recent
        )
    }

    func sync(context: ModelContext, forceReload: Bool = false, bookmarkedCount suppliedBookmarkedCount: Int? = nil) {
        guard PersistenceController.canCommitUserData(in: context) else { return }
        guard context.container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else { return }

        var recent = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.messageCount > 0 },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        recent.fetchLimit = 5
        var conversations: [Conversation] = []
        if showsRecentTitles {
            recent.predicate = #Predicate { $0.isPinned && $0.messageCount > 0 }
            conversations = (try? context.fetch(recent)) ?? []
            if conversations.count < 5 {
                recent.predicate = #Predicate { !$0.isPinned && $0.messageCount > 0 }
                recent.fetchLimit = 5 - conversations.count
                conversations += (try? context.fetch(recent)) ?? []
            }
        }
        let providers = (try? context.fetch(FetchDescriptor<ProviderConfig>())) ?? []
        let bookmarkedCount: Int
        if let suppliedBookmarkedCount {
            bookmarkedCount = suppliedBookmarkedCount
        } else {
            bookmarkedCount = (try? context.fetchCount(
                FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.isBookmarked && !$0.isContextDivider })
            )) ?? 0
        }

        let snapshot = Self.makeSnapshot(
            conversations: conversations,
            providers: providers,
            bookmarkedCount: bookmarkedCount,
            showsRecentTitles: showsRecentTitles,
            appLockEnabled: AppPreferences.shared.appLockEnabled
        )
        if !forceReload, let last = lastSyncedSnapshot, last.samePayload(as: snapshot) {
            return
        }
        do {
            try WidgetSnapshotStore().save(snapshot)
            lastSyncedSnapshot = snapshot
        } catch {
            lastSyncedSnapshot = nil
        }
        WidgetCenter.shared.reloadTimelines(ofKind: QuickEntryWidgetKind.quickLaunch)
    }

    func setShowsRecentTitles(_ enabled: Bool, context: ModelContext) {
        UserDefaults.standard.set(enabled, forKey: Self.showRecentTitlesKey)
        UserDefaults(suiteName: WidgetSnapshotStore.groupID)?.set(enabled, forKey: Self.showRecentTitlesKey)
        sync(context: context, forceReload: true)
    }
}
