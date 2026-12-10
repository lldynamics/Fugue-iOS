import Foundation
import Observation
import UIKit

extension Notification.Name {
    static let iosBoxWebDAVAuthorizationChanged = Notification.Name("IOSBoxWebDAVAuthorizationChanged")
}

@MainActor
@Observable
final class AppPreferences {
    static let shared = AppPreferences()

    enum FontScaleOption: Double, CaseIterable, Identifiable {
        case compact = 0.92
        case standard = 1.0
        case comfortable = 1.08
        case large = 1.18

        var id: Double { rawValue }

        var label: String {
            switch self {
            case .compact: return String(localized: "紧凑")
            case .standard: return String(localized: "标准")
            case .comfortable: return String(localized: "舒适")
            case .large: return String(localized: "大字")
            }
        }
    }

    enum ChatMessageStyle: String, CaseIterable, Identifiable {
        case editorial
        case bubble

        var id: String { rawValue }

        var label: String {
            switch self {
            case .editorial: return String(localized: "章节眉批流")
            case .bubble: return String(localized: "柔和微气泡")
            }
        }
    }

    enum AppLockGracePeriod: Int, CaseIterable, Identifiable {
        case immediately = 0
        case oneMinute = 60
        case fiveMinutes = 300
        case fifteenMinutes = 900

        var id: Int { rawValue }

        var label: String {
            switch self {
            case .immediately: return String(localized: "立即锁定")
            case .oneMinute: return String(localized: "1 分钟后")
            case .fiveMinutes: return String(localized: "5 分钟后")
            case .fifteenMinutes: return String(localized: "15 分钟后")
            }
        }
    }

    private enum Keys {
        static let fontScale = "iosbox.pref.fontScale"
        static let accentTheme = "iosbox.pref.accentTheme"
        static let chatMessageStyle = "iosbox.pref.chatMessageStyle"
        static let literarySerifBody = "iosbox.pref.literarySerifBody"
        static let codeDefaultLineNumbers = "iosbox.pref.codeDefaultLineNumbers"
        static let hapticFeedbackEnabled = "iosbox.pref.hapticFeedbackEnabled"
        static let autoCollapseReasoning = "iosbox.pref.autoCollapseReasoning"
        static let hardwareKeyboardReturnToSend = "iosbox.pref.hardwareKeyboardReturnToSend"
        static let defaultTarget = "iosbox.pref.defaultTarget"
        static let defaultFallbackTarget = "iosbox.pref.defaultFallbackTarget"
        static let defaultUtilityTarget = "iosbox.pref.defaultUtilityTarget"
        static let automaticPersonalMemory = "iosbox.pref.automaticPersonalMemory"
        static let preferOnDeviceUtilityTasks = "iosbox.pref.preferOnDeviceUtilityTasks"
        static let defaultAssistant = "iosbox.pref.defaultAssistant"
        static let recentModelIDs = "iosbox.pref.recentModelIDs"
        static let customGroupTemplates = "iosbox.pref.customGroupTemplates"
        static let audioTranscriptionProviderID = "iosbox.pref.audioTranscriptionProviderID"
        static let audioTranscriptionModel = "iosbox.pref.audioTranscriptionModel"
        static let audioTranscriptionLanguage = "iosbox.pref.audioTranscriptionLanguage"
        static let useCloudTTS = "iosbox.pref.useCloudTTS"
        static let cloudTTSProviderID = "iosbox.pref.cloudTTSProviderID"
        static let cloudTTSModel = "iosbox.pref.cloudTTSModel"
        static let cloudTTSVoice = "iosbox.pref.cloudTTSVoice"
        static let simpleDailyMode = "iosbox.pref.simpleDailyMode"
        static let monthlyBudgetLimit = "iosbox.pref.monthlyBudgetLimit"
        static let monthlyBudgetCurrency = "iosbox.pref.monthlyBudgetCurrency"
        static let monthlyBudgetAlertRatio = "iosbox.pref.monthlyBudgetAlertRatio"
        static let webDAVServerURL = "iosbox.pref.webDAVServerURL"
        static let webDAVUsername = "iosbox.pref.webDAVUsername"
        static let webDAVRemotePath = "iosbox.pref.webDAVRemotePath"
        static let webDAVLastSyncEpoch = "iosbox.pref.webDAVLastSyncEpoch"
        static let webDAVAutoSyncEnabled = "iosbox.pref.webDAVAutoSyncEnabled"
        static let webDAVAutoSyncIntervalMinutes = "iosbox.pref.webDAVAutoSyncIntervalMinutes"
        static let webDAVLastRemoteETag = "iosbox.pref.webDAVLastRemoteETag"
        static let webDAVLastRemoteModifiedEpoch = "iosbox.pref.webDAVLastRemoteModifiedEpoch"
        static let webDAVLastAutoSyncSummary = "iosbox.pref.webDAVLastAutoSyncSummary"
        static let webDAVWorkspaceChangeID = "iosbox.pref.webDAVWorkspaceChangeID"
        static let webDAVUsesBoundCredentials = "iosbox.pref.webDAVUsesBoundCredentials"
        static let appLockEnabled = "iosbox.pref.appLockEnabled"
        static let appLockGraceSeconds = "iosbox.pref.appLockGraceSeconds"
        static let privacyBlurOnBackground = "iosbox.pref.privacyBlurOnBackground"
        static let autoRollingSummaryEnabled = "iosbox.pref.autoRollingSummaryEnabled"
        static let moduleGroupChatEnabled = "iosbox.pref.moduleGroupChatEnabled"
        static let moduleBookFriendsEnabled = "iosbox.pref.moduleBookFriendsEnabled"
        static let moduleEnglishCoachEnabled = "iosbox.pref.moduleEnglishCoachEnabled"
        static let moduleArenaEnabled = "iosbox.pref.moduleArenaEnabled"
        static let moduleUsageTabEnabled = "iosbox.pref.moduleUsageTabEnabled"
        static let tokenSavingsPreset = "iosbox.pref.tokenSavingsPreset"
        static let customTokenSavings = "iosbox.pref.customTokenSavings"
        static let friendMemoryInterval = "iosbox.pref.friendMemoryInterval"
        static let toolRoundLimit = "iosbox.pref.toolRoundLimit"
        static let compactKnowledgeReferences = "iosbox.pref.compactKnowledgeReferences"
        static let mediaMessageLimit = "iosbox.pref.mediaMessageLimit"
        static let historyTextBudget = "iosbox.pref.historyTextBudget"
        static let relevantMemoryOnly = "iosbox.pref.relevantMemoryOnly"
        static let deduplicateToolResults = "iosbox.pref.deduplicateToolResults"
        static let batchRollingSummaries = "iosbox.pref.batchRollingSummaries"
        static let excerptHistoricalDocuments = "iosbox.pref.excerptHistoricalDocuments"
        static let imageUploadQuality = ImageUploadQuality.defaultsKey
        static let activeWebSearchEngine = WebSearchClient.activeEngineDefaultsKey
        static let searxngBaseURL = WebSearchClient.searxngBaseURLDefaultsKey
    }

    @ObservationIgnored private let defaults: UserDefaults

    private(set) var tokenSavingsPreset: TokenSavingsPreset = .standard
    @ObservationIgnored private var applyingTokenSavingsPreset = false

    private func persistTokenOption<T: Equatable>(_ value: T, previous: T, key: String) {
        defaults.set(value, forKey: key)
        if value != previous, !applyingTokenSavingsPreset, tokenSavingsPreset != .custom {
            tokenSavingsPreset = .custom
            defaults.set(TokenSavingsPreset.custom.rawValue, forKey: Keys.tokenSavingsPreset)
        }
    }

    private func persistTrimmed(_ value: String, fallback: String? = nil, key: String) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set((clean.isEmpty ? fallback : clean) ?? clean, forKey: key)
    }

    private func persistDate(_ date: Date?, key: String) {
        if let date {
            defaults.set(date.timeIntervalSince1970, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private func persistWebDAVField(_ value: String, previous: String, fallback: String? = nil, key: String) {
        if previous != value { didChangeWebDAVConfiguration() }
        persistTrimmed(value, fallback: fallback, key: key)
    }

    func selectTokenSavingsPreset(_ preset: TokenSavingsPreset) {
        guard preset != tokenSavingsPreset else { return }
        if tokenSavingsPreset == .custom, let data = try? JSONEncoder().encode(TokenSavingsOptions(self)) {
            defaults.set(data, forKey: Keys.customTokenSavings)
        }

        applyingTokenSavingsPreset = true
        defer { applyingTokenSavingsPreset = false }
        if let options = preset.options {
            options.apply(to: self)
        } else if let data = defaults.data(forKey: Keys.customTokenSavings),
                  let saved = try? JSONDecoder().decode(TokenSavingsOptions.self, from: data) {
            saved.apply(to: self)
        }
        tokenSavingsPreset = preset
        defaults.set(preset.rawValue, forKey: Keys.tokenSavingsPreset)
    }

    var friendMemoryInterval: Int { didSet { persistTokenOption(friendMemoryInterval, previous: oldValue, key: Keys.friendMemoryInterval) } }
    var toolRoundLimit: Int { didSet { persistTokenOption(toolRoundLimit, previous: oldValue, key: Keys.toolRoundLimit) } }
    var compactKnowledgeReferences: Bool { didSet { persistTokenOption(compactKnowledgeReferences, previous: oldValue, key: Keys.compactKnowledgeReferences) } }
    var automaticPassageLimit: Int { compactKnowledgeReferences ? 2 : 4 }
    var toolPassageLimit: Int { compactKnowledgeReferences ? 2 : 5 }
    var mediaMessageLimit: Int { didSet { persistTokenOption(mediaMessageLimit, previous: oldValue, key: Keys.mediaMessageLimit) } }
    var historyTextBudget: Int { didSet { persistTokenOption(historyTextBudget, previous: oldValue, key: Keys.historyTextBudget) } }
    var relevantMemoryOnly: Bool { didSet { persistTokenOption(relevantMemoryOnly, previous: oldValue, key: Keys.relevantMemoryOnly) } }
    var deduplicateToolResults: Bool { didSet { persistTokenOption(deduplicateToolResults, previous: oldValue, key: Keys.deduplicateToolResults) } }
    var batchRollingSummaries: Bool { didSet { persistTokenOption(batchRollingSummaries, previous: oldValue, key: Keys.batchRollingSummaries) } }
    var excerptHistoricalDocuments: Bool { didSet { persistTokenOption(excerptHistoricalDocuments, previous: oldValue, key: Keys.excerptHistoricalDocuments) } }

    var simpleDailyMode: Bool { didSet { defaults.set(simpleDailyMode, forKey: Keys.simpleDailyMode) } }
    var hardwareKeyboardReturnToSend: Bool { didSet { defaults.set(hardwareKeyboardReturnToSend, forKey: Keys.hardwareKeyboardReturnToSend) } }

    var monthlyBudgetLimit: Double {
        didSet { defaults.set((monthlyBudgetLimit.isFinite && monthlyBudgetLimit > 0) ? monthlyBudgetLimit : 0, forKey: Keys.monthlyBudgetLimit) }
    }
    var monthlyBudgetCurrency: String { didSet { persistTrimmed(monthlyBudgetCurrency, fallback: "USD", key: Keys.monthlyBudgetCurrency) } }
    var monthlyBudgetAlertRatio: Double {
        didSet { defaults.set(min(max(monthlyBudgetAlertRatio.isFinite ? monthlyBudgetAlertRatio : 0.8, 0.5), 0.95), forKey: Keys.monthlyBudgetAlertRatio) }
    }

    private(set) var webDAVConfigurationGeneration: UInt64 = 0
    private(set) var webDAVAutoSyncGeneration: UInt64 = 0

    func didChangeWebDAVConfiguration() {
        webDAVConfigurationGeneration &+= 1
        NotificationCenter.default.post(name: .iosBoxWebDAVAuthorizationChanged, object: nil)
    }

    var webDAVUsesBoundCredentials: Bool {
        get { defaults.bool(forKey: Keys.webDAVUsesBoundCredentials) }
        set { defaults.set(newValue, forKey: Keys.webDAVUsesBoundCredentials) }
    }

    var webDAVServerURL: String { didSet { persistWebDAVField(webDAVServerURL, previous: oldValue, key: Keys.webDAVServerURL) } }
    var webDAVUsername: String { didSet { persistWebDAVField(webDAVUsername, previous: oldValue, key: Keys.webDAVUsername) } }
    var webDAVRemotePath: String {
        didSet { persistWebDAVField(webDAVRemotePath, previous: oldValue, fallback: "Fugue/fugue-sync.enc.json", key: Keys.webDAVRemotePath) }
    }
    var webDAVLastSyncAt: Date? { didSet { persistDate(webDAVLastSyncAt, key: Keys.webDAVLastSyncEpoch) } }

    static let validWebDAVAutoSyncIntervals = [5, 15, 30, 60]

    static func sanitizedWebDAVSyncInterval(_ minutes: Int) -> Int {
        validWebDAVAutoSyncIntervals.contains(minutes) ? minutes : 15
    }

    var webDAVAutoSyncEnabled: Bool {
        didSet {
            defaults.set(webDAVAutoSyncEnabled, forKey: Keys.webDAVAutoSyncEnabled)
            if oldValue != webDAVAutoSyncEnabled {
                webDAVAutoSyncGeneration &+= 1
                NotificationCenter.default.post(name: .iosBoxWebDAVAuthorizationChanged, object: nil)
            }
        }
    }

    var webDAVAutoSyncIntervalMinutes: Int {
        didSet {
            let clean = Self.sanitizedWebDAVSyncInterval(webDAVAutoSyncIntervalMinutes)
            if clean != webDAVAutoSyncIntervalMinutes { webDAVAutoSyncIntervalMinutes = clean }
            defaults.set(clean, forKey: Keys.webDAVAutoSyncIntervalMinutes)
        }
    }

    var webDAVLastRemoteETag: String { didSet { defaults.set(webDAVLastRemoteETag, forKey: Keys.webDAVLastRemoteETag) } }
    var webDAVLastRemoteModifiedAt: Date? { didSet { persistDate(webDAVLastRemoteModifiedAt, key: Keys.webDAVLastRemoteModifiedEpoch) } }
    var webDAVLastAutoSyncSummary: String { didSet { defaults.set(webDAVLastAutoSyncSummary, forKey: Keys.webDAVLastAutoSyncSummary) } }
    var webDAVWorkspaceChangeID: String { didSet { defaults.set(webDAVWorkspaceChangeID, forKey: Keys.webDAVWorkspaceChangeID) } }

    var appLockEnabled: Bool { didSet { defaults.set(appLockEnabled, forKey: Keys.appLockEnabled) } }
    var appLockGracePeriod: AppLockGracePeriod { didSet { defaults.set(appLockGracePeriod.rawValue, forKey: Keys.appLockGraceSeconds) } }
    var privacyBlurOnBackground: Bool { didSet { defaults.set(privacyBlurOnBackground, forKey: Keys.privacyBlurOnBackground) } }
    var fontScale: Double { didSet { defaults.set(fontScale, forKey: Keys.fontScale) } }
    var accentTheme: DS.AccentTheme { didSet { defaults.set(accentTheme.rawValue, forKey: Keys.accentTheme) } }
    var chatMessageStyle: ChatMessageStyle { didSet { defaults.set(chatMessageStyle.rawValue, forKey: Keys.chatMessageStyle) } }
    var literarySerifBody: Bool { didSet { defaults.set(literarySerifBody, forKey: Keys.literarySerifBody) } }
    var codeDefaultLineNumbers: Bool { didSet { defaults.set(codeDefaultLineNumbers, forKey: Keys.codeDefaultLineNumbers) } }
    var hapticFeedbackEnabled: Bool { didSet { defaults.set(hapticFeedbackEnabled, forKey: Keys.hapticFeedbackEnabled) } }
    var autoCollapseReasoning: Bool { didSet { defaults.set(autoCollapseReasoning, forKey: Keys.autoCollapseReasoning) } }
    var autoRollingSummaryEnabled: Bool { didSet { persistTokenOption(autoRollingSummaryEnabled, previous: oldValue, key: Keys.autoRollingSummaryEnabled) } }
    var moduleGroupChatEnabled: Bool { didSet { defaults.set(moduleGroupChatEnabled, forKey: Keys.moduleGroupChatEnabled) } }
    var moduleBookFriendsEnabled: Bool { didSet { defaults.set(moduleBookFriendsEnabled, forKey: Keys.moduleBookFriendsEnabled) } }
    var moduleEnglishCoachEnabled: Bool { didSet { defaults.set(moduleEnglishCoachEnabled, forKey: Keys.moduleEnglishCoachEnabled) } }
    var moduleArenaEnabled: Bool { didSet { defaults.set(moduleArenaEnabled, forKey: Keys.moduleArenaEnabled) } }
    var moduleUsageTabEnabled: Bool { didSet { defaults.set(moduleUsageTabEnabled, forKey: Keys.moduleUsageTabEnabled) } }
    var imageUploadQuality: ImageUploadQuality { didSet { defaults.set(imageUploadQuality.rawValue, forKey: Keys.imageUploadQuality) } }

    var showsUsageTab: Bool { !simpleDailyMode && moduleUsageTabEnabled }
    var showsGroupChat: Bool { !simpleDailyMode && moduleGroupChatEnabled }
    var showsArena: Bool { moduleArenaEnabled }
    var showsBookFriends: Bool { moduleBookFriendsEnabled }
    var showsEnglishCoach: Bool { moduleEnglishCoachEnabled }

    var defaultTargetID: String? { didSet { defaults.set(defaultTargetID, forKey: Keys.defaultTarget) } }
    var defaultFallbackTargetID: String? { didSet { defaults.set(defaultFallbackTargetID, forKey: Keys.defaultFallbackTarget) } }
    var defaultUtilityTargetID: String? { didSet { defaults.set(defaultUtilityTargetID, forKey: Keys.defaultUtilityTarget) } }
    private(set) var personalMemoryGeneration: UInt64 = 0
    var automaticPersonalMemory: Bool {
        didSet {
            guard automaticPersonalMemory != oldValue else { return }
            personalMemoryGeneration &+= 1
            defaults.set(automaticPersonalMemory, forKey: Keys.automaticPersonalMemory)
        }
    }
    var preferOnDeviceUtilityTasks: Bool { didSet { defaults.set(preferOnDeviceUtilityTasks, forKey: Keys.preferOnDeviceUtilityTasks) } }
    var activeWebSearchEngine: WebSearchEngine { didSet { defaults.set(activeWebSearchEngine.rawValue, forKey: Keys.activeWebSearchEngine) } }
    var searxngBaseURL: String { didSet { persistTrimmed(searxngBaseURL, key: Keys.searxngBaseURL) } }
    var defaultAssistantID: UUID? { didSet { defaults.set(defaultAssistantID?.uuidString, forKey: Keys.defaultAssistant) } }

    func resolvedUtilityTarget(in providers: [ProviderConfig]) -> ResolvedModelTarget? {
        guard let id = defaultUtilityTargetID else { return nil }
        return ProviderConfig.readyTargets(in: providers).first { $0.id == id }
    }

    func initialTarget(from ready: [ResolvedModelTarget]) -> ResolvedModelTarget? {
        if let defaultTargetID { return ready.first { $0.id == defaultTargetID } }
        return ready.count == 1 ? ready[0] : nil
    }

    func newChat(providers: [ProviderConfig], presets: [AssistantPreset], arena: Bool = false) -> Conversation {
        let ready = ProviderConfig.readyTargets(in: providers)
        let primary = initialTarget(from: ready)
        let chat = Conversation(title: Conversation.defaultTitle, isArenaMode: arena && ready.count >= 2,
                                primaryTarget: primary, arenaTargets: Array(ready.prefix(2)))
        if !arena,
           let fallbackID = defaultFallbackTargetID,
           fallbackID != primary?.id,
           let fallback = ready.first(where: { $0.id == fallbackID }) {
            chat.assistanceSettings.fallbackTargets = [fallback]
            chat.assistanceSettings.fallbackEnabled = true
        }
        if let preset = presets.first(where: { $0.id == defaultAssistantID }) { chat.applyPreset(preset) }
        return chat
    }

    var recentModelIDs: [String] { didSet { defaults.set(recentModelIDs, forKey: Keys.recentModelIDs) } }

    var customGroupTemplates: [GroupRoomTemplate] {
        didSet {
            if let data = try? JSONEncoder().encode(customGroupTemplates) {
                defaults.set(data, forKey: Keys.customGroupTemplates)
            }
        }
    }

    var audioTranscriptionProviderID: UUID? { didSet { defaults.set(audioTranscriptionProviderID?.uuidString, forKey: Keys.audioTranscriptionProviderID) } }
    var audioTranscriptionModel: String { didSet { persistTrimmed(audioTranscriptionModel, fallback: "whisper-1", key: Keys.audioTranscriptionModel) } }
    var audioTranscriptionLanguage: String { didSet { persistTrimmed(audioTranscriptionLanguage, key: Keys.audioTranscriptionLanguage) } }
    var useCloudTTS: Bool { didSet { defaults.set(useCloudTTS, forKey: Keys.useCloudTTS) } }
    var cloudTTSProviderID: UUID? { didSet { defaults.set(cloudTTSProviderID?.uuidString, forKey: Keys.cloudTTSProviderID) } }
    var cloudTTSModel: String { didSet { persistTrimmed(cloudTTSModel, fallback: "tts-1", key: Keys.cloudTTSModel) } }
    var cloudTTSVoice: String { didSet { persistTrimmed(cloudTTSVoice, fallback: "alloy", key: Keys.cloudTTSVoice) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        func bool(_ key: String, default fallback: Bool = false) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        func trimmed(_ key: String, default fallback: String = "") -> String {
            let value = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? fallback : value
        }
        func uuid(_ key: String) -> UUID? {
            defaults.string(forKey: key).flatMap(UUID.init(uuidString:))
        }
        func epochDate(_ key: String) -> Date? {
            let epoch = defaults.double(forKey: key)
            return epoch > 0 ? Date(timeIntervalSince1970: epoch) : nil
        }
        func rawEnum<T: RawRepresentable>(_ key: String, default fallback: T) -> T where T.RawValue: Sendable {
            guard let raw = defaults.object(forKey: key) as? T.RawValue else { return fallback }
            return T(rawValue: raw) ?? fallback
        }
        func choice(_ key: String, options: [Int], fallback: Int) -> Int {
            let parsed = (defaults.object(forKey: key) as? Int) ?? defaults.string(forKey: key).flatMap(Int.init)
            guard let value = parsed, options.contains(value) else { return fallback }
            return value
        }

        self.defaultTargetID = defaults.string(forKey: Keys.defaultTarget)
        self.defaultFallbackTargetID = defaults.string(forKey: Keys.defaultFallbackTarget)
        self.defaultUtilityTargetID = defaults.string(forKey: Keys.defaultUtilityTarget)
        self.automaticPersonalMemory = bool(Keys.automaticPersonalMemory)
        self.preferOnDeviceUtilityTasks = bool(Keys.preferOnDeviceUtilityTasks)
        self.activeWebSearchEngine = WebSearchClient.activeEngine(defaults: defaults)
        self.searxngBaseURL = WebSearchClient.searxngBaseURL(defaults: defaults)
        self.defaultAssistantID = uuid(Keys.defaultAssistant)
        self.audioTranscriptionProviderID = uuid(Keys.audioTranscriptionProviderID)
        self.audioTranscriptionModel = trimmed(Keys.audioTranscriptionModel, default: "whisper-1")
        self.audioTranscriptionLanguage = trimmed(Keys.audioTranscriptionLanguage)
        self.useCloudTTS = bool(Keys.useCloudTTS)
        self.cloudTTSProviderID = uuid(Keys.cloudTTSProviderID)
        self.cloudTTSModel = trimmed(Keys.cloudTTSModel, default: "tts-1")
        self.cloudTTSVoice = trimmed(Keys.cloudTTSVoice, default: "alloy")
        let storedScale = defaults.double(forKey: Keys.fontScale)
        self.fontScale = storedScale > 0.5 ? storedScale : 1.0
        self.accentTheme = rawEnum(Keys.accentTheme, default: .vermilion)
        self.chatMessageStyle = rawEnum(Keys.chatMessageStyle, default: .editorial)
        self.literarySerifBody = bool(Keys.literarySerifBody, default: true)
        self.codeDefaultLineNumbers = bool(Keys.codeDefaultLineNumbers)
        self.hapticFeedbackEnabled = bool(Keys.hapticFeedbackEnabled, default: true)
        self.autoCollapseReasoning = bool(Keys.autoCollapseReasoning, default: true)
        self.recentModelIDs = defaults.stringArray(forKey: Keys.recentModelIDs) ?? []
        if let data = defaults.data(forKey: Keys.customGroupTemplates),
           let decoded = try? JSONDecoder().decode([GroupRoomTemplate].self, from: data) {
            self.customGroupTemplates = decoded
        } else {
            self.customGroupTemplates = []
        }
        self.simpleDailyMode = bool(Keys.simpleDailyMode)
        self.hardwareKeyboardReturnToSend = bool(Keys.hardwareKeyboardReturnToSend)
        let storedBudget = defaults.double(forKey: Keys.monthlyBudgetLimit)
        self.monthlyBudgetLimit = (storedBudget.isFinite && storedBudget > 0) ? storedBudget : 0
        self.monthlyBudgetCurrency = trimmed(Keys.monthlyBudgetCurrency, default: "USD")
        let storedAlert = defaults.double(forKey: Keys.monthlyBudgetAlertRatio)
        self.monthlyBudgetAlertRatio = (storedAlert.isFinite && storedAlert >= 0.5 && storedAlert <= 0.95) ? storedAlert : 0.8
        self.webDAVServerURL = defaults.string(forKey: Keys.webDAVServerURL) ?? ""
        self.webDAVUsername = defaults.string(forKey: Keys.webDAVUsername) ?? ""
        self.webDAVRemotePath = trimmed(Keys.webDAVRemotePath, default: "Fugue/fugue-sync.enc.json")
        self.webDAVLastSyncAt = epochDate(Keys.webDAVLastSyncEpoch)
        self.webDAVAutoSyncEnabled = bool(Keys.webDAVAutoSyncEnabled)
        self.webDAVAutoSyncIntervalMinutes = Self.sanitizedWebDAVSyncInterval(defaults.integer(forKey: Keys.webDAVAutoSyncIntervalMinutes))
        self.webDAVLastRemoteETag = defaults.string(forKey: Keys.webDAVLastRemoteETag) ?? ""
        self.webDAVLastRemoteModifiedAt = epochDate(Keys.webDAVLastRemoteModifiedEpoch)
        self.webDAVLastAutoSyncSummary = defaults.string(forKey: Keys.webDAVLastAutoSyncSummary) ?? ""
        self.webDAVWorkspaceChangeID = defaults.string(forKey: Keys.webDAVWorkspaceChangeID) ?? ""
        self.appLockEnabled = bool(Keys.appLockEnabled)
        self.appLockGracePeriod = rawEnum(Keys.appLockGraceSeconds, default: .immediately)
        self.privacyBlurOnBackground = bool(Keys.privacyBlurOnBackground)
        friendMemoryInterval = choice(Keys.friendMemoryInterval, options: [0, 4, 8], fallback: FriendMemoryStore.autoExtractMinNewMessages)
        toolRoundLimit = choice(Keys.toolRoundLimit, options: [1, 3, 6], fallback: AgentToolRunner.maxToolRounds)
        compactKnowledgeReferences = bool(Keys.compactKnowledgeReferences)
        mediaMessageLimit = choice(Keys.mediaMessageLimit, options: [0, 1, 2], fallback: PromptAssembler.mediaTurnsToKeep)
        historyTextBudget = choice(Keys.historyTextBudget, options: [2048, 8192, 16384], fallback: 0)
        relevantMemoryOnly = bool(Keys.relevantMemoryOnly)
        deduplicateToolResults = bool(Keys.deduplicateToolResults)
        batchRollingSummaries = bool(Keys.batchRollingSummaries)
        excerptHistoricalDocuments = bool(Keys.excerptHistoricalDocuments, default: true)
        self.autoRollingSummaryEnabled = bool(Keys.autoRollingSummaryEnabled)
        // Persist the initial choice once, before a fresh install gets its first-launch seed flag.
        for key in [Keys.moduleGroupChatEnabled, Keys.moduleEnglishCoachEnabled] where defaults.object(forKey: key) == nil {
            defaults.set(DataSeeder.hasSeededInstallation(defaults), forKey: key)
        }
        self.moduleGroupChatEnabled = bool(Keys.moduleGroupChatEnabled)
        self.moduleBookFriendsEnabled = bool(Keys.moduleBookFriendsEnabled, default: true)
        self.moduleEnglishCoachEnabled = bool(Keys.moduleEnglishCoachEnabled)
        self.moduleArenaEnabled = bool(Keys.moduleArenaEnabled, default: true)
        self.moduleUsageTabEnabled = bool(Keys.moduleUsageTabEnabled, default: true)
        self.imageUploadQuality = ImageUploadQuality.current(defaults: defaults)

        let savedPreset = defaults.string(forKey: Keys.tokenSavingsPreset).flatMap(TokenSavingsPreset.init(rawValue:)) ?? .standard
        tokenSavingsPreset = savedPreset.options == TokenSavingsOptions(self) ? savedPreset : .custom
    }

    func recordRecentModel(_ target: ResolvedModelTarget, maxCount: Int = 8) {
        var updated = recentModelIDs.filter { $0 != target.id }
        updated.insert(target.id, at: 0)
        if updated.count > maxCount {
            updated = Array(updated.prefix(maxCount))
        }
        if updated != recentModelIDs {
            recentModelIDs = updated
        }
    }

    func addCustomGroupTemplate(_ template: GroupRoomTemplate) {
        customGroupTemplates.insert(template, at: 0)
    }

    func removeCustomGroupTemplate(id: String) {
        customGroupTemplates.removeAll { $0.id == id }
    }

    func triggerLightHaptic() {
        guard hapticFeedbackEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func triggerSelectionHaptic() {
        guard hapticFeedbackEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
