import CryptoKit
import Foundation
import FugueCore
import Synchronization

public enum GatewayUnsupportedFeature: String, Codable, CaseIterable, Sendable {
    case streamOptions = "stream_options"
    case promptCaching = "prompt_caching"
    case nativeSearch = "native_search"
    case thinkingConfig = "thinking_config"
    case reasoningContent = "reasoning_content"
    case reasoningParams = "reasoning_params"
    case reasoningSummary = "reasoning_summary"
    case encryptedReasoning = "encrypted_reasoning"
    case maxCompletionTokens = "max_completion_tokens"
    case requiresMaxCompletionTokens = "requires_max_completion_tokens"
    case samplingParams = "sampling_params"
    case storeFlag = "store_flag"
}

/// Remembers optional wire parameters that a gateway/model rejected with HTTP 400–422.
public final class GatewayCapabilityCache: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var features: Set<GatewayUnsupportedFeature>
        public var updatedAt: Date

        public init(features: Set<GatewayUnsupportedFeature>, updatedAt: Date) {
            self.features = features
            self.updatedAt = updatedAt
        }
    }

    public static let shared = GatewayCapabilityCache()
    public static let storageKey = "com.iosbox.gatewayCapabilityNegations.v1"

    private let entries: Mutex<[String: Entry]>
    private nonisolated(unsafe) let defaults: UserDefaults?
    private let ttlSeconds: TimeInterval
    private let maxEntries: Int

    public init(
        defaults: UserDefaults? = .standard,
        ttlSeconds: TimeInterval = 7 * 24 * 3600,
        maxEntries: Int = 256
    ) {
        self.defaults = defaults
        self.ttlSeconds = ttlSeconds
        self.maxEntries = maxEntries
        let initial: [String: Entry]
        if let data = defaults?.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            initial = decoded
        } else {
            initial = [:]
        }
        self.entries = Mutex(initial)
    }

    public static func cacheKey(protocolType: APIProtocolType, baseURL: String, modelID: String, chatGPTPlan: Bool = false) -> String {
        let cleanURL = baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = "\(protocolType.rawValue)|\(cleanURL)|\(cleanModel)"
        let digest = SHA256.hash(data: Data((chatGPTPlan ? "chatgpt-plan|" + raw : raw).utf8))
        return digest.lowercaseHexString()
    }

    public func unsupportedFeatures(
        protocolType: APIProtocolType,
        baseURL: String,
        modelID: String,
        chatGPTPlan: Bool = false,
        now: Date = Date()
    ) -> Set<GatewayUnsupportedFeature> {
        let key = Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: modelID, chatGPTPlan: chatGPTPlan)
        return entries.withLock { map in
            guard let entry = map[key] else { return [] }
            if now.timeIntervalSince(entry.updatedAt) > ttlSeconds {
                map.removeValue(forKey: key)
                persist(map)
                return []
            }
            return entry.features
        }
    }

    public func isUnsupported(
        _ feature: GatewayUnsupportedFeature,
        protocolType: APIProtocolType,
        baseURL: String,
        modelID: String,
        chatGPTPlan: Bool = false,
        now: Date = Date()
    ) -> Bool {
        unsupportedFeatures(
            protocolType: protocolType,
            baseURL: baseURL,
            modelID: modelID,
            chatGPTPlan: chatGPTPlan, now: now
        ).contains(feature)
    }

    public func markUnsupported(
        _ features: Set<GatewayUnsupportedFeature>,
        protocolType: APIProtocolType,
        baseURL: String,
        modelID: String,
        chatGPTPlan: Bool = false,
        now: Date = Date()
    ) {
        guard !features.isEmpty else { return }
        let key = Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: modelID, chatGPTPlan: chatGPTPlan)
        entries.withLock { map in
            var merged = map[key]?.features ?? []
            merged.formUnion(features)
            map[key] = Entry(features: merged, updatedAt: now)
            if map.count > maxEntries {
                let sortedKeys = map.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
                for k in sortedKeys.prefix(map.count - maxEntries) {
                    map.removeValue(forKey: k)
                }
            }
            persist(map)
        }
    }

    public func clearAll() {
        entries.withLock {
            $0.removeAll()
            defaults?.removeObject(forKey: Self.storageKey)
        }
    }

    public func degradedModelCount(protocolType: APIProtocolType, baseURL: String, modelIDs: [String], chatGPTPlan: Bool = false, now: Date = Date()) -> Int {
        guard !modelIDs.isEmpty else { return 0 }
        let keys = Set(modelIDs.map { Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: $0, chatGPTPlan: chatGPTPlan) })
        return entries.withLock { map in
            keys.filter { key in
                guard let entry = map[key] else { return false }
                return now.timeIntervalSince(entry.updatedAt) <= ttlSeconds && !entry.features.isEmpty
            }.count
        }
    }

    @discardableResult
    public func clear(protocolType: APIProtocolType, baseURL: String, modelIDs: [String], chatGPTPlan: Bool = false) -> Int {
        let keys = Set(modelIDs.map { Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: $0, chatGPTPlan: chatGPTPlan) })
        guard !keys.isEmpty else { return 0 }
        return entries.withLock { map -> Int in
            var removed = 0
            for key in keys where map.removeValue(forKey: key) != nil {
                removed += 1
            }
            if removed > 0 {
                if map.isEmpty {
                    defaults?.removeObject(forKey: Self.storageKey)
                } else {
                    persist(map)
                }
            }
            return removed
        }
    }

    private func persist(_ snapshot: [String: Entry]) {
        guard let defaults, let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
