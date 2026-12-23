import Foundation
import Security
import Synchronization
import os

public extension Notification.Name {
    static let iosBoxCredentialsChanged = Notification.Name("IOSBoxCredentialsChanged")
}

public protocol CredentialsStore: Sendable {
    @discardableResult func saveAPIKey(_ rawKey: String, for providerID: UUID) -> Bool
    func loadAPIKey(for providerID: UUID) -> String
    func loadExtraAPIKeys(for providerID: UUID) -> [String]
    @discardableResult func saveExtraAPIKeys(_ keys: [String], for providerID: UUID) -> Bool
    func loadAllAPIKeys(for providerID: UUID) -> [String]
    func hasAPIKey(for providerID: UUID) -> Bool
    func deleteAPIKey(for providerID: UUID)
    func restoreSecretIfMissing(_ value: String, account: String) -> Bool
    @discardableResult func saveSecret(_ rawValue: String, account: String) -> Bool
    func loadSecret(account: String) -> String
    func deleteSecret(account: String)
    func clearCache()
}

public extension CredentialsStore {
    func clearCache() {}
}

public final class KeychainService: CredentialsStore, Sendable {
    public static let shared = KeychainService()

    private let serviceName: String
    private static var accessibilityAttribute: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    private static let migratableMarker = Data("Fugue-migratable-v1".utf8)
    private struct CachedSecret: Equatable {
        let value: String
        let deviceOnly: Bool
    }
    private struct CacheState {
        var entries: [String: CachedSecret] = [:]
        var revisions: [String: UInt64] = [:]
    }

    /// Only holds values that were confirmed by the Keychain (successful read/write or a
    /// definite "not found"), so a transient failure is never cached as "no key".
    private let cache = Mutex<CacheState>(CacheState())
    private let logger = FugueLog.keychain

    public init(serviceName: String = "com.iosbox.app.provider-keys") {
        self.serviceName = serviceName
    }

    // MARK: - Provider API keys (account = local credential UUID)

    public static func extraKeysAccount(providerID: UUID) -> String {
        "\(providerID.uuidString)/extra-keys"
    }

    public static func maskedKeyPreview(_ rawKey: String) -> String {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count <= 8 {
            return String(repeating: "•", count: max(4, trimmed.count))
        }
        let prefix = String(trimmed.prefix(4))
        let suffix = String(trimmed.suffix(4))
        return "\(prefix)••••\(suffix)"
    }

    @discardableResult
    public func saveAPIKey(_ rawKey: String, for providerID: UUID) -> Bool {
        saveRevocableSecret(rawKey, account: providerID.uuidString)
    }

    public func loadAPIKey(for providerID: UUID) -> String {
        loadSecret(account: providerID.uuidString)
    }

    public func loadExtraAPIKeys(for providerID: UUID) -> [String] {
        let raw = loadSecret(account: Self.extraKeysAccount(providerID: providerID))
        return (try? Self.decodeExtraAPIKeys(raw)) ?? []
    }

    public static func decodeExtraAPIKeys(_ raw: String) throws -> [String] {
        guard !raw.isEmpty else { return [] }
        let decoded = try JSONDecoder().decode([String].self, from: Data(raw.utf8))
        var seen = Set<String>()
        return decoded.compactMap { item in
            let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t).inserted else { return nil }
            return t
        }
    }

    @discardableResult
    public func saveExtraAPIKeys(_ keys: [String], for providerID: UUID) -> Bool {
        guard let value = Self.encodedExtraAPIKeys(keys) else { return false }
        return saveSecret(value.isEmpty ? "[]" : value, account: Self.extraKeysAccount(providerID: providerID))
    }

    public static func encodedExtraAPIKeys(_ keys: [String]) -> String? {
        var seen = Set<String>()
        let cleaned = keys.compactMap { item -> String? in
            let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t).inserted else { return nil }
            return t
        }
        guard !cleaned.isEmpty else { return "" }
        return (try? JSONEncoder().encode(cleaned)).flatMap { String(data: $0, encoding: .utf8) }
    }

    public func loadAllAPIKeys(for providerID: UUID) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for candidate in [loadAPIKey(for: providerID)] + loadExtraAPIKeys(for: providerID) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public func hasAPIKey(for providerID: UUID) -> Bool {
        !loadAllAPIKeys(for: providerID).isEmpty
    }

    public func deleteAPIKey(for providerID: UUID) {
        deleteSecret(account: providerID.uuidString)
        deleteSecret(account: Self.extraKeysAccount(providerID: providerID))
    }

    // MARK: - Secret custom header values

    public static func headerAccount(providerID: UUID, headerID: UUID) -> String {
        "\(providerID.uuidString)/header/\(headerID.uuidString)"
    }

    // MARK: - Generic secrets

    public func secretRevision(account: String) -> UInt64 {
        cache.withLock { $0.revisions[account, default: 0] }
    }

    public enum SecretReadState: Equatable {
        case missing
        case value(String)
        case unavailable(OSStatus)
    }

    /// Distinguishes missing values, unavailable Keychain data, and revocation markers.
    public func readSecretState(account: String) -> SecretReadState {
        cache.withLock { _ in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var item: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return .missing }
            guard status == errSecSuccess else { return .unavailable(status) }
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                return .unavailable(errSecDecode)
            }
            return .value(value)
        }
    }

    /// Insert-only restore preserves a local credential even during an unavailable read or a concurrent write.
    public func restoreSecretIfMissing(_ value: String, account: String) -> Bool {
        restoreSecretIfMissing(value, account: account, trimWhitespace: true)
    }

    public func restoreExactSecretIfMissing(_ value: String, account: String) -> Bool {
        restoreSecretIfMissing(value, account: account, trimWhitespace: false)
    }

    /// For keys needed to decrypt application data restored through an encrypted device backup.
    public func restoreMigratableSecretIfMissing(_ value: String, account: String) -> Bool {
        restoreSecretIfMissing(value, account: account, trimWhitespace: true, deviceOnly: false)
    }

    private func restoreSecretIfMissing(_ value: String, account: String, trimWhitespace: Bool, deviceOnly: Bool = true) -> Bool {
        let trimmed = trimWhitespace ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
        guard !trimmed.isEmpty else { return true }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: deviceOnly ? Self.accessibilityAttribute : kSecAttrAccessibleAfterFirstUnlock,
            kSecAttrGeneric as String: deviceOnly ? Data() : Self.migratableMarker,
            kSecValueData as String: Data(trimmed.utf8)
        ]
        let status = cache.withLock { store -> OSStatus in
            let status = SecItemAdd(item as CFDictionary, nil)
            store.entries[account] = status == errSecSuccess ? CachedSecret(value: trimmed, deviceOnly: deviceOnly) : nil
            if status == errSecSuccess { store.revisions[account, default: 0] &+= 1 }
            return status
        }
        return status == errSecSuccess || status == errSecDuplicateItem
    }

    /// Saves (or, for an empty value, deletes) a secret. Returns false if the Keychain rejected it.
    @discardableResult
    public func saveSecret(_ rawValue: String, account: String) -> Bool {
        saveSecret(rawValue, account: account, retainEmpty: false)
    }

    /// An explicitly cleared key remains an empty Keychain item. Insert-only backup
    /// restoration therefore preserves revocation while a newly configured key can replace it.
    @discardableResult
    public func saveRevocableSecret(_ rawValue: String, account: String) -> Bool {
        saveSecret(rawValue, account: account, retainEmpty: true)
    }

    @discardableResult
    public func saveRevocableExactSecret(_ rawValue: String, account: String) -> Bool {
        saveSecret(rawValue, account: account, retainEmpty: true, trimWhitespace: false)
    }

    @discardableResult
    public func saveMigratableRevocableSecret(_ rawValue: String, account: String) -> Bool {
        saveSecret(rawValue, account: account, retainEmpty: true, deviceOnly: false)
    }

    private func saveSecret(_ rawValue: String, account: String, retainEmpty: Bool, trimWhitespace: Bool = true, deviceOnly: Bool = true) -> Bool {
        let trimmed = trimWhitespace ? rawValue.trimmingCharacters(in: .whitespacesAndNewlines) : rawValue
        let result: (alreadyEqual: Bool, ok: Bool, status: OSStatus) = cache.withLock { store in
            let cached = CachedSecret(value: trimmed, deviceOnly: deviceOnly)
            if !trimmed.isEmpty, store.entries[account] == cached {
                return (true, true, errSecSuccess)
            }
            let baseQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account
            ]
            let ok: Bool
            let status: OSStatus
            if trimmed.isEmpty && !retainEmpty {
                status = SecItemDelete(baseQuery as CFDictionary)
                ok = status == errSecSuccess || status == errSecItemNotFound
                store.entries[account] = ok ? CachedSecret(value: "", deviceOnly: true) : nil
            } else {
                let data = Data(trimmed.utf8)
                let updateStatus = SecItemUpdate(
                    baseQuery as CFDictionary,
                    [
                        kSecValueData as String: data,
                        kSecAttrGeneric as String: deviceOnly ? Data() : Self.migratableMarker,
                        kSecAttrAccessible as String: deviceOnly ? Self.accessibilityAttribute : kSecAttrAccessibleAfterFirstUnlock
                    ] as CFDictionary
                )
                if updateStatus == errSecItemNotFound {
                    var addQuery = baseQuery
                    addQuery[kSecValueData as String] = data
                    addQuery[kSecAttrGeneric as String] = deviceOnly ? Data() : Self.migratableMarker
                    addQuery[kSecAttrAccessible as String] = deviceOnly ? Self.accessibilityAttribute : kSecAttrAccessibleAfterFirstUnlock
                    status = SecItemAdd(addQuery as CFDictionary, nil)
                } else {
                    status = updateStatus
                }
                ok = status == errSecSuccess
                store.entries[account] = ok ? cached : nil
            }
            if ok { store.revisions[account, default: 0] &+= 1 }
            return (false, ok, status)
        }

        if result.alreadyEqual { return true }
        if !result.ok {
            if trimmed.isEmpty {
                logger.error("Keychain delete failed: \(result.status)")
            } else {
                logger.error("Keychain save failed: \(result.status)")
            }
        } else {
            Self.publishCredentialChange()
        }
        return result.ok
    }

    public func loadSecret(account: String) -> String {
        cache.withLock { store in
            if let cached = store.entries[account] { return cached.value }
            let baseQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account
            ]
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                store.entries[account] = CachedSecret(value: "", deviceOnly: true)
                return ""
            }
            guard status == errSecSuccess, let item = result as? [String: Any],
                  let data = item[kSecValueData as String] as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                logger.error("Keychain read failed: \(status)")
                return ""
            }
            // Preserve the accessibility explicitly selected for restoration keys across cache clears.
            let deviceOnly = item[kSecAttrGeneric as String] as? Data != Self.migratableMarker
            if deviceOnly, item[kSecAttrAccessible as String] as? String != Self.accessibilityAttribute as String {
                let upgraded = SecItemUpdate(baseQuery as CFDictionary,
                                             [kSecAttrAccessible as String: Self.accessibilityAttribute] as CFDictionary)
                guard upgraded == errSecSuccess else { return value }
            }
            store.entries[account] = CachedSecret(value: value, deviceOnly: deviceOnly)
            return value
        }
    }

    public func deleteSecret(account: String) {
        let (ok, status) = cache.withLock { store -> (Bool, OSStatus) in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account
            ]
            let status = SecItemDelete(query as CFDictionary)
            let ok = status == errSecSuccess || status == errSecItemNotFound
            store.entries[account] = ok ? CachedSecret(value: "", deviceOnly: true) : nil
            if ok { store.revisions[account, default: 0] &+= 1 }
            return (ok, status)
        }
        if !ok {
            logger.error("Keychain delete failed: \(status)")
        }
        Self.publishCredentialChange()
    }

    private static func publishCredentialChange() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .iosBoxCredentialsChanged, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .iosBoxCredentialsChanged, object: nil)
            }
        }
    }

    /// Evicts all in-memory cached secrets (e.g. when privacy lock engages or app enters background).
    public func clearCache() {
        cache.withLock { store in
            store.entries.removeAll(keepingCapacity: false)
        }
    }
}

/// Coalesces rapid keystrokes in API key fields so typing does not write to the Keychain
/// and republish App Group credentials on every character, while guaranteeing immediate
/// persistence on paste, focus loss, verification, or view dismissal.
@MainActor
public final class APIKeySaveCoordinator {
    private let saveHandler: (String) -> Bool
    private let delay: Duration
    private var pendingTask: Task<Void, Never>?
    public private(set) var pendingValue: String?
    public private(set) var lastSavedValue: String

    public var onResult: ((Bool, String) -> Void)?

    public init(
        initialValue: String = "",
        delay: Duration = .milliseconds(350),
        saveHandler: @escaping (String) -> Bool
    ) {
        self.lastSavedValue = initialValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.delay = delay
        self.saveHandler = saveHandler
    }

    public var hasUnsavedChanges: Bool {
        pendingValue != nil
    }

    public func resetInitial(_ loadedValue: String) {
        pendingTask?.cancel()
        pendingTask = nil
        pendingValue = nil
        lastSavedValue = loadedValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func scheduleSave(_ rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingTask?.cancel()
        pendingTask = nil
        guard trimmed != lastSavedValue else {
            pendingValue = nil
            return
        }
        pendingValue = rawValue
        let wait = delay
        pendingTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: wait)
            } catch {
                return
            }
            _ = self?.flushNow()
        }
    }

    @discardableResult
    public func flushNow(overrideValue: String? = nil) -> Bool? {
        pendingTask?.cancel()
        pendingTask = nil
        guard let raw = overrideValue ?? pendingValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if overrideValue == nil && trimmed == lastSavedValue {
            pendingValue = nil
            return true
        }
        pendingValue = nil
        let ok = saveHandler(trimmed)
        if ok {
            lastSavedValue = trimmed
        } else {
            pendingValue = raw
        }
        onResult?(ok, trimmed)
        return ok
    }
}
