import CryptoKit
import Foundation
import Synchronization

/// Persists optional per-provider connection overrides (such as custom stream idle timeouts).
public final class ProviderConnectionSettingsStore: Sendable {
    public static let shared = ProviderConnectionSettingsStore()
    public static let storageKey = "com.iosbox.providerConnectionSettings.v1"
    public static let supportedTimeoutOptions = [0, 30, 60, 120, 300]

    public struct Settings: Codable, Equatable, Sendable {
        public var idleTimeoutSeconds: Int = 0
        public var keyLabels: [String: String]? = nil

        public var isEmpty: Bool {
            idleTimeoutSeconds <= 0 && (keyLabels?.isEmpty ?? true)
        }

        public init(idleTimeoutSeconds: Int = 0, keyLabels: [String: String]? = nil) {
            self.idleTimeoutSeconds = idleTimeoutSeconds
            self.keyLabels = keyLabels
        }
    }

    private let entries: Mutex<[String: Settings]>
    private nonisolated(unsafe) let defaults: UserDefaults
    private let credentialsStore: any CredentialsStore
    private static let hmacKeyAccount = "provider-connection-settings-hmac-v1"
    private let cachedHMACKey = Mutex<SymmetricKey?>(nil)

    public init(defaults: UserDefaults = .standard, credentialsStore: any CredentialsStore = KeychainService.shared) {
        self.defaults = defaults
        self.credentialsStore = credentialsStore
        let initial: [String: Settings]
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Settings].self, from: data) {
            initial = decoded
        } else {
            initial = [:]
        }
        self.entries = Mutex(initial)
    }

    public static func keyDigest(for rawKey: String) -> String {
        let clean = EndpointRedactor.sanitizedAPIKey(rawKey)
        guard !clean.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(clean.utf8))
        return digest.prefix(16).lowercaseHexString()
    }

    private func loadOrCreateHMACKey() -> SymmetricKey? {
        cachedHMACKey.withLock { cached in
            if let cached { return cached }
            let existing = credentialsStore.loadSecret(account: Self.hmacKeyAccount)
            if let data = Data(base64Encoded: existing), data.count == 32 {
                let key = SymmetricKey(data: data)
                cached = key
                return key
            }
            let generated = SymmetricKey(size: .bits256)
            let encoded = generated.withUnsafeBytes { Data($0).base64EncodedString() }
            if credentialsStore.restoreSecretIfMissing(encoded, account: Self.hmacKeyAccount) {
                let stored = credentialsStore.loadSecret(account: Self.hmacKeyAccount)
                if let data = Data(base64Encoded: stored), data.count == 32 {
                    let key = SymmetricKey(data: data)
                    cached = key
                    return key
                }
            }
            return nil
        }
    }

    private func storageKeyDigest(for rawKey: String) -> (primary: String, legacy: String)? {
        let clean = EndpointRedactor.sanitizedAPIKey(rawKey)
        guard !clean.isEmpty else { return nil }
        let legacy = Self.keyDigest(for: clean)
        guard let hmacKey = loadOrCreateHMACKey() else {
            return (legacy, legacy)
        }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(clean.utf8), using: hmacKey)
        return ("h1:" + mac.prefix(16).lowercaseHexString(), legacy)
    }

    public func idleTimeoutSeconds(for providerID: UUID) -> Int {
        entries.withLock { map in
            let val = map[providerID.uuidString]?.idleTimeoutSeconds ?? 0
            return val > 0 ? min(max(val, 5), 3600) : 0
        }
    }

    public func setIdleTimeoutSeconds(_ seconds: Int, for providerID: UUID) {
        let normalized = seconds > 0 ? min(max(seconds, 5), 3600) : 0
        let idKey = providerID.uuidString
        entries.withLock { map in
            var current = map[idKey] ?? Settings()
            current.idleTimeoutSeconds = normalized
            if current.isEmpty {
                map.removeValue(forKey: idKey)
            } else {
                map[idKey] = current
            }
            persist(map)
        }
    }

    public func keyLabel(for rawKey: String, providerID: UUID) -> String? {
        guard let keys = storageKeyDigest(for: rawKey) else { return nil }
        return entries.withLock { map in
            let labels = map[providerID.uuidString]?.keyLabels
            let stored = (labels?[keys.primary] ?? labels?[keys.legacy])?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (stored?.isEmpty == false) ? stored : nil
        }
    }

    public func setKeyLabel(_ label: String?, for rawKey: String, providerID: UUID) {
        guard let keys = storageKeyDigest(for: rawKey) else { return }
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let idKey = providerID.uuidString
        entries.withLock { map in
            var current = map[idKey] ?? Settings()
            var labels = current.keyLabels ?? [:]
            if keys.primary != keys.legacy {
                labels.removeValue(forKey: keys.legacy)
            }
            if cleanLabel.isEmpty {
                labels.removeValue(forKey: keys.primary)
            } else {
                labels[keys.primary] = String(cleanLabel.prefix(40))
            }
            current.keyLabels = labels.isEmpty ? nil : labels
            if current.isEmpty {
                map.removeValue(forKey: idKey)
            } else {
                map[idKey] = current
            }
            persist(map)
        }
    }

    public func remove(for providerID: UUID) {
        entries.withLock { map in
            if map.removeValue(forKey: providerID.uuidString) != nil {
                persist(map)
            }
        }
    }

    public static func timeoutLabel(for seconds: Int) -> String {
        if seconds <= 0 {
            return String(localized: "自动（常规 45s / 推理与本地 120s）")
        }
        return String(localized: "\(seconds) 秒")
    }

    private func persist(_ snapshot: [String: Settings]) {
        if snapshot.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
