import Foundation
import LocalAuthentication
import Observation
import SwiftUI
import FugueCore
import FugueExtensionShared

enum BiometryKind: Equatable, Sendable {
    case faceID
    case touchID
    case opticID
    case passcodeOnly

    var displayName: String {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        case .passcodeOnly: return String(localized: "设备密码")
        }
    }

    var systemImage: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .passcodeOnly: return "lock"
        }
    }
}

@MainActor
@Observable
final class AppLockController {
    static let shared = AppLockController()
    nonisolated static let sharedAppLockFlagKey = WidgetSnapshotStore.sharedLockKey

    nonisolated static func syncSharedAppLockState(_ enabled: Bool) {
        let defaults = UserDefaults(suiteName: SystemEntryLocation.groupID)
        let hadStoredValue = defaults?.object(forKey: sharedAppLockFlagKey) != nil
        let previousValue = defaults?.bool(forKey: sharedAppLockFlagKey) ?? false
        if !hadStoredValue || previousValue != enabled {
            defaults?.set(enabled, forKey: sharedAppLockFlagKey)
            if previousValue != enabled {
                SystemEntryLocation.setAuthorizationDeadline(nil)
                SystemEntryLocation.invalidateAuthorization()
            }
        }
    }

    private(set) var isLocked = false {
        didSet {
            if isLocked && !oldValue {
                lockGeneration &+= 1
                NotificationCenter.default.post(name: .iosBoxMCPAuthorizationChanged, object: nil)
                NotificationCenter.default.post(name: .iosBoxWebDAVAuthorizationChanged, object: nil)
                SystemEntryLocation.invalidateAuthorization()
                KeychainService.shared.clearCache()
                LiveVoiceRegistry.shared.stopAllForPrivacyLock()
                AudioRecorderService.pauseAllForPrivacyLock()
                SpeechService.shared.stopDictationIfActive()
                SpeechService.shared.stopSpeaking()
                CoachSpeechRuntime.shared.stopRecording()
                CoachSpeechRuntime.shared.stopSpeaking()
            }
        }
    }
    private(set) var lockGeneration: UInt64 = 0
    private(set) var isAuthenticating = false
    private(set) var isPrivacyShieldVisible = false
    var lastError: String?

    @ObservationIgnored private var authenticationEpoch: UInt64 = 0
    @ObservationIgnored private var isBackgrounded = false
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var lockDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var didCancelCurrentLock = false
    @ObservationIgnored private var suppressNextInactiveShield = false
    @ObservationIgnored private var suppressResetTask: Task<Void, Never>?
    @ObservationIgnored private var cachedBiometry: (kind: BiometryKind, evaluatedAt: ContinuousClock.Instant)?

    var biometryKind: BiometryKind {
        let now = ContinuousClock.now
        if let cached = cachedBiometry, now - cached.evaluatedAt < .seconds(30) {
            return cached.kind
        }
        return refreshBiometryKind(at: now)
    }

    @discardableResult
    func refreshBiometryKind(at now: ContinuousClock.Instant = .now) -> BiometryKind {
        let context = LAContext()
        var error: NSError?
        let kind: BiometryKind
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            switch context.biometryType {
            case .faceID: kind = .faceID
            case .touchID: kind = .touchID
            case .opticID: kind = .opticID
            case .none: kind = .passcodeOnly
            @unknown default: kind = .passcodeOnly
            }
        } else {
            kind = .passcodeOnly
        }
        cachedBiometry = (kind, now)
        return kind
    }

    static func canAuthenticateDeviceOwner() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    static func shouldLock(
        lockEnabled: Bool,
        backgroundedAt: Date?,
        now: Date,
        graceSeconds: TimeInterval
    ) -> Bool {
        guard lockEnabled else { return false }
        guard let backgroundedAt else { return true }
        let elapsed = now.timeIntervalSince(backgroundedAt)
        return elapsed < 0 || elapsed >= max(0, graceSeconds)
    }

    func effectiveIsLocked(
        preferences suppliedPreferences: AppPreferences? = nil,
        now: Date = Date()
    ) -> Bool {
        let preferences = suppliedPreferences ?? .shared
        guard preferences.appLockEnabled else { return false }
        if isLocked { return true }
        if let backgroundedAt {
            return Self.shouldLock(
                lockEnabled: true,
                backgroundedAt: backgroundedAt,
                now: now,
                graceSeconds: TimeInterval(preferences.appLockGracePeriod.rawValue)
            )
        }
        return false
    }

    @discardableResult
    func evaluatePendingLockIfNeeded(
        preferences suppliedPreferences: AppPreferences? = nil,
        now: Date = Date()
    ) -> Bool {
        let preferences = suppliedPreferences ?? .shared
        guard preferences.appLockEnabled else {
            isLocked = false
            return false
        }
        if !isLocked, effectiveIsLocked(preferences: preferences, now: now) {
            isLocked = true
            isPrivacyShieldVisible = true
        }
        return isLocked
    }

    private func resetUnlockedState(clearBackgroundedAt: Bool = true, clearError: Bool = false) {
        isLocked = false
        isPrivacyShieldVisible = false
        if clearBackgroundedAt { backgroundedAt = nil }
        didCancelCurrentLock = false
        if clearError { lastError = nil }
    }

    private func applyLockedState(didCancel: Bool) {
        isLocked = true
        isPrivacyShieldVisible = true
        didCancelCurrentLock = didCancel
        lastError = nil
    }

    func handleLaunch(preferences suppliedPreferences: AppPreferences? = nil) {
        let preferences = suppliedPreferences ?? .shared
        cachedBiometry = nil
        Self.syncSharedAppLockState(preferences.appLockEnabled)
        SystemEntryLocation.setAuthorizationDeadline(nil)
        guard preferences.appLockEnabled else {
            resetUnlockedState(clearBackgroundedAt: false)
            return
        }
        applyLockedState(didCancel: false)
    }

    func handleScenePhaseChange(
        _ newPhase: ScenePhase,
        preferences suppliedPreferences: AppPreferences? = nil,
        now: Date = Date(),
        autoAuthenticate: Bool = true
    ) {
        let preferences = suppliedPreferences ?? .shared
        Self.syncSharedAppLockState(preferences.appLockEnabled)
        switch newPhase {
        case .inactive:
            if !suppressNextInactiveShield && (preferences.appLockEnabled || preferences.privacyBlurOnBackground) {
                isPrivacyShieldVisible = true
            }

        case .background:
            isBackgrounded = true
            authenticationEpoch &+= 1
            if preferences.appLockEnabled {
                AudioRecorderService.pauseAllForPrivacyLock()
                KeychainService.shared.clearCache()
                if backgroundedAt == nil && !isLocked {
                    backgroundedAt = now
                }
                if let backgroundedAt, !isLocked {
                    let deadline = backgroundedAt.addingTimeInterval(TimeInterval(preferences.appLockGracePeriod.rawValue))
                    SystemEntryLocation.setAuthorizationDeadline(deadline)
                    lockDeadlineTask?.cancel()
                    let delay = deadline.timeIntervalSince(now)
                    if delay > 0 {
                        lockDeadlineTask = Task { @MainActor [weak self] in
                            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                            guard let self, self.backgroundedAt == backgroundedAt else { return }
                            _ = self.evaluatePendingLockIfNeeded(preferences: preferences)
                        }
                    }
                }
                if preferences.appLockGracePeriod.rawValue <= 0 {
                    isLocked = true
                }
                didCancelCurrentLock = false
                isPrivacyShieldVisible = true
            } else if preferences.privacyBlurOnBackground {
                isPrivacyShieldVisible = true
            }

        case .active:
            isBackgrounded = false
            cachedBiometry = nil
            lockDeadlineTask?.cancel()
            lockDeadlineTask = nil
            if preferences.appLockEnabled {
                if evaluatePendingLockIfNeeded(preferences: preferences, now: now) {
                    if autoAuthenticate && !isAuthenticating && !didCancelCurrentLock {
                        Task { @MainActor [weak self] in
                            _ = await self?.authenticate()
                        }
                    }
                } else {
                    backgroundedAt = nil
                    isPrivacyShieldVisible = false
                }
            } else {
                resetUnlockedState()
            }

        @unknown default:
            break
        }
        if newPhase == .active { SystemEntryLocation.setAuthorizationDeadline(nil) }
    }

    func lockNow() {
        authenticationEpoch &+= 1
        applyLockedState(didCancel: true)
    }

    @discardableResult
    func authenticate(
        reason: String? = nil,
        authenticator: ((String) async throws -> Bool)? = nil
    ) async -> Bool {
        guard !isAuthenticating, !isBackgrounded, !Task.isCancelled else { return false }
        let epoch = authenticationEpoch
        let generation = lockGeneration
        func isCurrent() -> Bool {
            !Task.isCancelled && !isBackgrounded && epoch == authenticationEpoch && generation == lockGeneration
        }
        isAuthenticating = true
        suppressResetTask?.cancel()
        suppressNextInactiveShield = true
        lastError = nil

        let usesCustomAuthenticator = authenticator != nil
        let resolvedReason = reason ?? String(localized: "解锁「夜奔」以查看你的私人对话与记忆")

        defer {
            isAuthenticating = false
            if usesCustomAuthenticator || !isLocked {
                suppressNextInactiveShield = false
            } else {
                suppressResetTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    self?.suppressNextInactiveShield = false
                }
            }
        }

        do {
            let success: Bool
            if let authenticator {
                success = try await authenticator(resolvedReason)
            } else {
                success = try await Self.evaluateDeviceOwner(reason: resolvedReason)
            }

            guard isCurrent() else { return false }
            if success {
                resetUnlockedState(clearError: true)
                return true
            } else {
                didCancelCurrentLock = true
                lastError = String(localized: "验证未通过，请重试。")
                return false
            }
        } catch let laError as LAError {
            guard isCurrent() else { return false }
            if laError.code == .passcodeNotSet && !usesCustomAuthenticator {
                if AppPreferences.shared.appLockEnabled {
                    isLocked = true
                    isPrivacyShieldVisible = true
                }
                didCancelCurrentLock = true
                lastError = String(localized: "当前设备未设置密码或生物识别，请先在系统「设置」中配置锁屏密码。")
                return false
            }
            didCancelCurrentLock = true
            switch laError.code {
            case .userCancel, .systemCancel, .appCancel:
                lastError = String(localized: "身份验证已取消，轻点下方按钮重试。")
            default:
                lastError = laError.localizedDescription
            }
            return false
        } catch {
            guard isCurrent() else { return false }
            didCancelCurrentLock = true
            lastError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func setLockEnabled(
        _ enabled: Bool,
        preferences suppliedPreferences: AppPreferences? = nil,
        authenticator: ((String) async throws -> Bool)? = nil
    ) async -> Bool {
        let preferences = suppliedPreferences ?? .shared
        let reason = enabled
            ? String(localized: "验证身份以开启「夜奔」隐私锁")
            : String(localized: "验证身份以关闭「夜奔」隐私锁")
        let epoch = authenticationEpoch
        let generation = lockGeneration
        let ok = await authenticate(reason: reason, authenticator: authenticator)
        guard ok, epoch == authenticationEpoch, generation == lockGeneration, !isBackgrounded,
              !Task.isCancelled, (!enabled || authenticator != nil || Self.canAuthenticateDeviceOwner()) else {
            return false
        }
        preferences.appLockEnabled = enabled
        Self.syncSharedAppLockState(enabled)
        resetUnlockedState(clearError: true)
        return true
    }

    private static func evaluateDeviceOwner(reason: String) async throws -> Bool {
        let context = LAContext()
        context.localizedFallbackTitle = String(localized: "使用设备密码")
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }
}
