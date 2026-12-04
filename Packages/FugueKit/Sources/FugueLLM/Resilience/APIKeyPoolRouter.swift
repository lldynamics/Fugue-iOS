import CryptoKit
import Foundation
import FugueCore
import Synchronization

/// Distributes traffic across a provider's API key pool via Round-Robin and temporarily
/// cools down keys that hit rate-limit (429) or auth/quota errors (401/402/403).
public final class APIKeyPoolRouter: Sendable {
    public static let shared = APIKeyPoolRouter()

    private struct RouterState: Sendable {
        var cursors: [String: Int] = [:]
        var cooldowns: [String: ContinuousClock.Instant] = [:]
    }

    private let state = Mutex(RouterState())

    public init() {}

    private struct TokenClaims: Decodable {
        let iss: String
    }

    private static func isOpenRouterAccessToken(_ key: String) -> Bool {
        guard let match = key.wholeMatch(of: #/[A-Za-z0-9_-]+\.([A-Za-z0-9_-]+)\.[A-Za-z0-9_-]+/#) else { return false }
        var payload = match.1.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONDecoder().decode(TokenClaims.self, from: data) else { return false }
        return claims.iss == "https://openrouter.ai" || claims.iss == "https://clerk.openrouter.ai"
    }

    public static func validatedKeys(_ rawKeys: [String], baseURL: String) throws -> [String] {
        let keys = rawKeys.map(LLMHTTPPolicy.sanitizedAPIKey)
        guard OpenAICompatibleAdapter.isOpenRouter(baseURL) else { return keys }
        var invalidSlots: [String] = []
        for (index, key) in keys.enumerated() where !key.isEmpty {
            if key.wholeMatch(of: #/sk-or-v1-[0-9a-f]{64}/#) != nil || isOpenRouterAccessToken(key) {
                continue
            }
            invalidSlots.append(index == 0 ? String(localized: "主 Key") : String(localized: "备用 Key #\(index)"))
        }
        guard invalidSlots.isEmpty else {
            throw LLMError.apiError(String(localized: "OpenRouter 的\(invalidSlots.formatted(.list(type: .and)))格式有误。请粘贴完整的 OpenRouter API Key（sk-or-v1- 开头）。"))
        }
        return keys
    }

    public func orderedKeys(
        from rawKeys: [String],
        protocolType: APIProtocolType,
        baseURL: String,
        now: ContinuousClock.Instant = .now
    ) throws -> [String] {
        let keys = try Self.validatedKeys(rawKeys, baseURL: baseURL)
        var unique: [String] = []
        var seen = Set<String>()
        for key in keys where !key.isEmpty && seen.insert(key).inserted {
            unique.append(key)
        }
        guard !unique.isEmpty else { return [""] }
        guard unique.count > 1 else { return unique }

        let poolID = Self.poolHash(protocolType: protocolType, baseURL: baseURL)
        let (healthy, cooling) = state.withLock { s -> ([String], [(key: String, until: ContinuousClock.Instant)]) in
            let start = s.cursors[poolID, default: 0] % unique.count
            s.cursors[poolID] = (start + 1) % unique.count

            var rotated: [String] = []
            rotated.reserveCapacity(unique.count)
            for offset in 0..<unique.count {
                rotated.append(unique[(start + offset) % unique.count])
            }

            var healthy: [String] = []
            var cooling: [(key: String, until: ContinuousClock.Instant)] = []
            for key in rotated {
                let kHash = Self.keyHash(poolID: poolID, key: key)
                if let until = s.cooldowns[kHash] {
                    if now < until {
                        cooling.append((key, until))
                    } else {
                        s.cooldowns.removeValue(forKey: kHash)
                        healthy.append(key)
                    }
                } else {
                    healthy.append(key)
                }
            }
            return (healthy, cooling)
        }

        let sortedCooling = cooling.sorted { $0.until < $1.until }
        return healthy + sortedCooling.map(\.key)
    }

    public func markUnhealthy(
        key: String,
        protocolType: APIProtocolType,
        baseURL: String,
        statusCode: Int,
        retryAfter: TimeInterval? = nil,
        now: ContinuousClock.Instant = .now
    ) {
        let trimmed = LLMHTTPPolicy.sanitizedAPIKey(key)
        guard !trimmed.isEmpty else { return }
        let poolID = Self.poolHash(protocolType: protocolType, baseURL: baseURL)
        let kHash = Self.keyHash(poolID: poolID, key: trimmed)
        let cooldownSec: TimeInterval
        if statusCode == 429 {
            cooldownSec = min(max(retryAfter ?? 30, 5), 600)
        } else {
            cooldownSec = 300
        }
        let ms = Int((cooldownSec * 1000).rounded())
        state.withLock { s in
            s.cooldowns[kHash] = now.advanced(by: .milliseconds(ms))
        }
    }

    public func markHealthy(key: String, protocolType: APIProtocolType, baseURL: String) {
        let trimmed = LLMHTTPPolicy.sanitizedAPIKey(key)
        guard !trimmed.isEmpty else { return }
        let poolID = Self.poolHash(protocolType: protocolType, baseURL: baseURL)
        let kHash = Self.keyHash(poolID: poolID, key: trimmed)
        state.withLock { _ = $0.cooldowns.removeValue(forKey: kHash) }
    }

    public func isCooling(
        key: String,
        protocolType: APIProtocolType,
        baseURL: String,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        remainingCooldownSeconds(key: key, protocolType: protocolType, baseURL: baseURL, now: now) != nil
    }

    public func remainingCooldownSeconds(
        key: String,
        protocolType: APIProtocolType,
        baseURL: String,
        now: ContinuousClock.Instant = .now
    ) -> Int? {
        let trimmed = LLMHTTPPolicy.sanitizedAPIKey(key)
        guard !trimmed.isEmpty else { return nil }
        let poolID = Self.poolHash(protocolType: protocolType, baseURL: baseURL)
        let kHash = Self.keyHash(poolID: poolID, key: trimmed)
        return state.withLock { s in
            guard let until = s.cooldowns[kHash] else { return nil }
            guard now < until else {
                s.cooldowns.removeValue(forKey: kHash)
                return nil
            }
            let dur = now.duration(to: until)
            let secs = Int(dur.components.seconds) + (dur.components.attoseconds > 0 ? 1 : 0)
            return max(1, secs)
        }
    }

    public func coolingKeyCount(
        keys: [String],
        protocolType: APIProtocolType,
        baseURL: String,
        now: ContinuousClock.Instant = .now
    ) -> Int {
        var seen = Set<String>()
        var count = 0
        for raw in keys {
            let trimmed = LLMHTTPPolicy.sanitizedAPIKey(raw)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            if remainingCooldownSeconds(key: trimmed, protocolType: protocolType, baseURL: baseURL, now: now) != nil {
                count += 1
            }
        }
        return count
    }

    public func resetAll() {
        state.withLock { s in
            s.cursors.removeAll()
            s.cooldowns.removeAll()
        }
    }

    private static func poolHash(protocolType: APIProtocolType, baseURL: String) -> String {
        let clean = baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let digest = SHA256.hash(data: Data("\(protocolType.rawValue)|\(clean)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func keyHash(poolID: String, key: String) -> String {
        let digest = SHA256.hash(data: Data("\(poolID)|\(key)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
