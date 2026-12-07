#if canImport(AppIntents)
import AppIntents
import Foundation

public protocol FugueQuickLaunchIntent: AppIntent {
    static var launchAction: QuickEntryAction { get }
}

public extension FugueQuickLaunchIntent {
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    static var openAppWhenRun: Bool { true }
    #if compiler(>=6.2) && os(iOS)
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
    #endif

    func recordLaunch(in inbox: QuickEntryInbox = .shared) {
        inbox.enqueue(Self.launchAction)
    }

    func perform() async throws -> some IntentResult {
        recordLaunch()
        return .result()
    }
}

public struct QuickNewChatIntent: FugueQuickLaunchIntent {
    public static let launchAction: QuickEntryAction = .newChat
    public static let title: LocalizedStringResource = "新建对话"
    public static let description = IntentDescription("立即打开「夜奔」并开始一段新对话。")
    public init() {}
}

public struct QuickVoiceNoteIntent: FugueQuickLaunchIntent {
    public static let launchAction: QuickEntryAction = .voiceNote
    public static let title: LocalizedStringResource = "开始录音纪要"
    public static let description = IntentDescription("立即打开「夜奔」录音与语音转纪要面板。")
    public init() {}
}

public struct QuickScanDocumentIntent: FugueQuickLaunchIntent {
    public static let launchAction: QuickEntryAction = .scanDocument
    public static let title: LocalizedStringResource = "扫描文档转文字"
    public static let description = IntentDescription("立即打开「夜奔」文档扫描相机，使用本地 OCR 提取文字。")
    public init() {}
}

public struct QuickBookmarksIntent: FugueQuickLaunchIntent {
    public static let launchAction: QuickEntryAction = .bookmarks
    public static let title: LocalizedStringResource = "打开收藏知识库"
    public static let description = IntentDescription("立即打开「夜奔」收藏夹查看已收藏的问答片段。")
    public init() {}
}
#endif
