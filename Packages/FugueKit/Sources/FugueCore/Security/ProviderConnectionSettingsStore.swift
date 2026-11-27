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

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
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
        let snapshot = entries.withLock { map -> [String: Settings] in
            var current = map[idKey] ?? Settings()
            current.idleTimeoutSeconds = normalized
            if current.isEmpty {
                map.removeValue(forKey: idKey)
            } else {
                map[idKey] = current
            }
            return map
        }
        persist(snapshot)
    }

    public func keyLabel(for rawKey: String, providerID: UUID) -> String? {
        let digest = Self.keyDigest(for: rawKey)
        guard !digest.isEmpty else { return nil }
        return entries.withLock { map in
            let stored = map[providerID.uuidString]?.keyLabels?[digest]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (stored?.isEmpty == false) ? stored : nil
        }
    }

    public func setKeyLabel(_ label: String?, for rawKey: String, providerID: UUID) {
        let digest = Self.keyDigest(for: rawKey)
        guard !digest.isEmpty else { return }
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let idKey = providerID.uuidString
        let snapshot = entries.withLock { map -> [String: Settings] in
            var current = map[idKey] ?? Settings()
            var labels = current.keyLabels ?? [:]
            if cleanLabel.isEmpty {
                labels.removeValue(forKey: digest)
            } else {
                labels[digest] = String(cleanLabel.prefix(40))
            }
            current.keyLabels = labels.isEmpty ? nil : labels
            if current.isEmpty {
                map.removeValue(forKey: idKey)
            } else {
                map[idKey] = current
            }
            return map
        }
        persist(snapshot)
    }

    public func remove(for providerID: UUID) {
        let (removed, snapshot) = entries.withLock { map -> (Bool, [String: Settings]) in
            let removed = map.removeValue(forKey: providerID.uuidString) != nil
            return (removed, map)
        }
        if removed {
            persist(snapshot)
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
