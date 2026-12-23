import Foundation
import Synchronization

public enum QuickEntryWidgetKind {
    public static let quickLaunch = "com.iosbox.widget.quick-launch"
}

public enum QuickEntryAction: String, CaseIterable, Codable, Sendable, Identifiable {
    case newChat = "new-chat"
    case voiceNote = "voice-note"
    case scanDocument = "scan-document"
    case review = "daily-review"
    case bookmarks = "bookmarks"

    public var id: String { rawValue }

    /// Keep the configured action first in every four-slot layout.
    public var gridActions: [QuickEntryAction] {
        let defaults: [QuickEntryAction] = [.newChat, .voiceNote, .scanDocument, .bookmarks]
        return [self] + defaults.filter { $0 != self }.prefix(3)
    }

    public var title: String {
        switch self {
        case .newChat: return String(localized: "新建对话")
        case .voiceNote: return String(localized: "录音纪要")
        case .scanDocument: return String(localized: "扫描文档")
        case .review: return String(localized: "今天复习")
        case .bookmarks: return String(localized: "收藏知识库")
        }
    }

    public var shortTitle: String {
        switch self {
        case .newChat: return String(localized: "新对话")
        case .voiceNote: return String(localized: "录音")
        case .scanDocument: return String(localized: "扫文档")
        case .review: return String(localized: "今天复习")
        case .bookmarks: return String(localized: "收藏")
        }
    }

    public var subtitle: String {
        switch self {
        case .newChat: return String(localized: "立即开始文字提问")
        case .voiceNote: return String(localized: "语音速记与会议纪要")
        case .scanDocument: return String(localized: "拍照扫描 + 本地 OCR")
        case .review: return String(localized: "练习与复习")
        case .bookmarks: return String(localized: "查看已收藏问答片段")
        }
    }

    public var systemImage: String {
        switch self {
        case .newChat: return "square.and.pencil"
        case .voiceNote: return "waveform.and.mic"
        case .scanDocument: return "doc.viewfinder"
        case .review: return "checklist"
        case .bookmarks: return "bookmark.fill"
        }
    }

    public var deepLinkURL: URL {
        URL(string: "iosbox://action/\(rawValue)")!
    }

    public var shortcutItemType: String {
        "com.iosbox.quickaction.\(rawValue)"
    }

    public init?(shortcutType: String) {
        let prefix = "com.iosbox.quickaction."
        guard shortcutType.hasPrefix(prefix) else { return nil }
        self.init(rawValue: String(shortcutType.dropFirst(prefix.count)))
    }
}

public enum SystemDeepLink: Equatable, Sendable {
    case conversation(UUID)
    case meetingSource(conversation: UUID, message: UUID)
    case projectTask(project: UUID, task: UUID)

    public static func projectTaskURL(project: UUID, task: UUID) -> URL {
        URL(string: "iosbox://project-task/\(project.uuidString)/\(task.uuidString)")!
    }

    public static func meetingURL(conversation: UUID, message: UUID) -> URL {
        URL(string: "iosbox://meeting/\(conversation.uuidString)/\(message.uuidString)")!
    }
    case action(QuickEntryAction)

    public static func parse(_ url: URL) -> SystemDeepLink? {
        guard url.scheme?.lowercased() == "iosbox",
              let host = url.host?.lowercased(),
              let rawSegment = url.pathComponents.first(where: { $0 != "/" && !$0.isEmpty }) else {
            return nil
        }

        switch host {
        case "project-task":
            let parts = url.pathComponents
            guard parts.count == 3, let project = UUID(uuidString: parts[1]),
                  let task = UUID(uuidString: parts[2]) else { return nil }
            return .projectTask(project: project, task: task)
        case "meeting":
            let ids = url.path.split(separator: "/")
            guard ids.count == 2, let chat = UUID(uuidString: String(ids[0])),
                  let message = UUID(uuidString: String(ids[1])) else { return nil }
            return .meetingSource(conversation: chat, message: message)
        case "conversation":
            guard let id = UUID(uuidString: rawSegment) else { return nil }
            return .conversation(id)
        case "action":
            guard let action = QuickEntryAction(rawValue: rawSegment.lowercased()) else { return nil }
            return .action(action)
        default:
            return nil
        }
    }
}

/// Thread-safe handoff box for foreground quick-entry AppIntents and Home Screen Quick Actions.
public final class QuickEntryInbox: Sendable {
    public static let shared = QuickEntryInbox()
    public static let didReceiveActionNotification = Notification.Name("IOSBoxQuickEntryActionRequested")

    private let pendingAction = Mutex<QuickEntryAction?>(nil)
    private let notificationCenter: NotificationCenter

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    public func enqueue(_ action: QuickEntryAction) {
        pendingAction.withLock { $0 = action }
        if Thread.isMainThread {
            notificationCenter.post(name: Self.didReceiveActionNotification, object: nil)
        } else {
            let center = notificationCenter
            DispatchQueue.main.async {
                center.post(name: Self.didReceiveActionNotification, object: nil)
            }
        }
    }

    public func consume() -> QuickEntryAction? {
        pendingAction.withLock { value in
            let current = value
            value = nil
            return current
        }
    }
}

public struct WidgetRecentConversation: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    public var isPinned: Bool

    public init(id: UUID, title: String, updatedAt: Date, isPinned: Bool) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.isPinned = isPinned
    }
}

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var readyModelCount: Int
    public var bookmarkedCount: Int
    public var showRecentTitles: Bool
    public var recentConversations: [WidgetRecentConversation]

    public init(
        updatedAt: Date,
        readyModelCount: Int,
        bookmarkedCount: Int,
        showRecentTitles: Bool,
        recentConversations: [WidgetRecentConversation]
    ) {
        self.updatedAt = updatedAt
        self.readyModelCount = readyModelCount
        self.bookmarkedCount = bookmarkedCount
        self.showRecentTitles = showRecentTitles
        self.recentConversations = recentConversations
    }

    public static let empty = WidgetSnapshot(
        updatedAt: Date.distantPast,
        readyModelCount: 0,
        bookmarkedCount: 0,
        showRecentTitles: false,
        recentConversations: []
    )

    public func samePayload(as other: WidgetSnapshot) -> Bool {
        readyModelCount == other.readyModelCount
            && bookmarkedCount == other.bookmarkedCount
            && showRecentTitles == other.showRecentTitles
            && recentConversations == other.recentConversations
    }
}

public struct WidgetSnapshotStore: Sendable {
    public static let sharedLockKey = "com.iosbox.sharedAppLockEnabled.v1"
    public static let recentTitlesKey = "com.iosbox.widgetShowRecentTitles.v1"
    public static var groupID: String {
        Bundle.main.object(forInfoDictionaryKey: "IOSBoxAppGroup") as? String ?? "group.com.iosbox.app"
    }

    private static let maxSnapshotBytes = 256 * 1024
    private let explicitFileURL: URL?

    public init(fileURL: URL? = nil) {
        self.explicitFileURL = fileURL
    }

    public func resolvedFileURL() -> URL? {
        if let explicitFileURL { return explicitFileURL }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupID) else {
            return nil
        }
        return container
            .appendingPathComponent("Widgets", isDirectory: true)
            .appendingPathComponent("snapshot.json")
    }

    public func load(appLockEnabled: Bool? = nil, recentTitlesEnabled: Bool? = nil) -> WidgetSnapshot {
        guard let url = resolvedFileURL(),
              FileManager.default.fileExists(atPath: url.path) else {
            return .empty
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maxSnapshotBytes + 1) ?? Data()
            guard data.count <= Self.maxSnapshotBytes else { return .empty }
            var value = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
            let shared = UserDefaults(suiteName: Self.groupID)
            let locked = appLockEnabled ?? ((shared?.object(forKey: Self.sharedLockKey) as? Bool) ?? true)
            // Older snapshots predate the shared preference and already contain the user's opt-in.
            let titlesEnabled = recentTitlesEnabled ?? (shared?.object(forKey: Self.recentTitlesKey) as? Bool ?? value.showRecentTitles)
            if locked {
                value.bookmarkedCount = 0
            }
            if locked || !titlesEnabled {
                value.showRecentTitles = false
                value.recentConversations = []
            }
            return value
        } catch {
            return .empty
        }
    }

    public func save(_ snapshot: WidgetSnapshot) throws {
        guard let url = resolvedFileURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var dirResource = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirResource.setResourceValues(values)
        var fileResource = url
        try? fileResource.setResourceValues(values)
    }
}
