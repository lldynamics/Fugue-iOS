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

    public static func cacheKey(protocolType: APIProtocolType, baseURL: String, modelID: String) -> String {
        let cleanURL = baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = "\(protocolType.rawValue)|\(cleanURL)|\(cleanModel)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func isUnsupported(
        _ feature: GatewayUnsupportedFeature,
        protocolType: APIProtocolType,
        baseURL: String,
        modelID: String,
        now: Date = Date()
    ) -> Bool {
        let key = Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: modelID)
        let (result, snapshotToPersist) = entries.withLock { map -> (Bool, [String: Entry]?) in
            guard let entry = map[key] else { return (false, nil) }
            if now.timeIntervalSince(entry.updatedAt) > ttlSeconds {
                map.removeValue(forKey: key)
                return (false, map)
            }
            return (entry.features.contains(feature), nil)
        }
        if let snapshotToPersist { persist(snapshotToPersist) }
        return result
    }

    public func markUnsupported(
        _ features: Set<GatewayUnsupportedFeature>,
        protocolType: APIProtocolType,
        baseURL: String,
        modelID: String,
        now: Date = Date()
    ) {
        guard !features.isEmpty else { return }
        let key = Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: modelID)
        let snapshot = entries.withLock { map -> [String: Entry] in
            var merged = map[key]?.features ?? []
            merged.formUnion(features)
            map[key] = Entry(features: merged, updatedAt: now)
            if map.count > maxEntries {
                let sortedKeys = map.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
                for k in sortedKeys.prefix(map.count - maxEntries) {
                    map.removeValue(forKey: k)
                }
            }
            return map
        }
        persist(snapshot)
    }

    public func clearAll() {
        entries.withLock { $0.removeAll() }
        defaults?.removeObject(forKey: Self.storageKey)
    }

    public func degradedModelCount(protocolType: APIProtocolType, baseURL: String, modelIDs: [String], now: Date = Date()) -> Int {
        guard !modelIDs.isEmpty else { return 0 }
        let keys = Set(modelIDs.map { Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: $0) })
        return entries.withLock { map in
            keys.filter { key in
                guard let entry = map[key] else { return false }
                return now.timeIntervalSince(entry.updatedAt) <= ttlSeconds && !entry.features.isEmpty
            }.count
        }
    }

    @discardableResult
    public func clear(protocolType: APIProtocolType, baseURL: String, modelIDs: [String]) -> Int {
        let keys = Set(modelIDs.map { Self.cacheKey(protocolType: protocolType, baseURL: baseURL, modelID: $0) })
        guard !keys.isEmpty else { return 0 }
        let (removed, snapshot) = entries.withLock { map -> (Int, [String: Entry]?) in
            var removed = 0
            for key in keys where map.removeValue(forKey: key) != nil {
                removed += 1
            }
            return (removed, removed > 0 ? map : nil)
        }
        if let snapshot {
            if snapshot.isEmpty {
                defaults?.removeObject(forKey: Self.storageKey)
            } else {
                persist(snapshot)
            }
        }
        return removed
    }

    private func persist(_ snapshot: [String: Entry]) {
        guard let defaults, let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// Single-task idle timer guarding both initial HTTP header wait and SSE inter-chunk gaps.
public final class StreamIdleWatchdog: Sendable {
    private struct WatchdogState: Sendable {
        var lastActivity: ContinuousClock.Instant
        var expired = false
        var stopped = false
        var task: Task<Void, Never>?
    }

    private let state: Mutex<WatchdogState>
    public let timeout: Duration

    public init(timeoutSeconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void) {
        let clamped = min(max(timeoutSeconds, 0.05), 3600)
        let ms = max(50, Int((clamped * 1000).rounded()))
        self.timeout = .milliseconds(ms)
        self.state = Mutex(WatchdogState(lastActivity: ContinuousClock.now))

        let task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let wait = self.remainingDuration() else { return }
                if wait <= .zero {
                    if self.markExpiredIfActive() {
                        onTimeout()
                        return
                    }
                    continue
                }
                do {
                    try await Task.sleep(for: wait, clock: .continuous)
                } catch {
                    return
                }
            }
        }
        self.state.withLock { s in
            if s.stopped {
                task.cancel()
            } else {
                s.task = task
            }
        }
    }

    public func touch() {
        state.withLock { s in
            if !s.stopped {
                s.lastActivity = ContinuousClock.now
            }
        }
    }

    public var didExpire: Bool {
        state.withLock { $0.expired }
    }

    public func stop() {
        let t = state.withLock { s -> Task<Void, Never>? in
            s.stopped = true
            let task = s.task
            s.task = nil
            return task
        }
        t?.cancel()
    }

    private func remainingDuration() -> Duration? {
        state.withLock { s in
            guard !s.stopped else { return nil }
            let deadline = s.lastActivity.advanced(by: timeout)
            return ContinuousClock.now.duration(to: deadline)
        }
    }

    private func markExpiredIfActive() -> Bool {
        state.withLock { s in
            guard !s.stopped else { return false }
            let deadline = s.lastActivity.advanced(by: timeout)
            guard ContinuousClock.now >= deadline else { return false }
            s.expired = true
            s.stopped = true
            return true
        }
    }
}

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
        let keys = rawKeys.map(LLMClient.sanitizedAPIKey)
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
        let trimmed = LLMClient.sanitizedAPIKey(key)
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
        let trimmed = LLMClient.sanitizedAPIKey(key)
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
        let trimmed = LLMClient.sanitizedAPIKey(key)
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
            let trimmed = LLMClient.sanitizedAPIKey(raw)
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

public struct LLMHTTPStatusError: Error, Sendable {
    public let statusCode: Int
    public let message: String
    public let retryAfterSeconds: TimeInterval?

    public init(statusCode: Int, message: String, retryAfterSeconds: TimeInterval?) {
        self.statusCode = statusCode
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
    }
}

private final class AttemptCancellationBox: Sendable {
    private struct BoxState: Sendable {
        var task: Task<Void, Error>?
        var urlTask: URLSessionTask?
        var cancelled = false
    }

    private let state = Mutex(BoxState())

    func bind(task: Task<Void, Error>) {
        let shouldCancel = state.withLock { s -> Bool in
            s.task = task
            return s.cancelled
        }
        if shouldCancel { task.cancel() }
    }

    func bind(urlTask: URLSessionTask) {
        let shouldCancel = state.withLock { s -> Bool in
            s.urlTask = urlTask
            return s.cancelled
        }
        if shouldCancel { urlTask.cancel() }
    }

    func cancel() {
        let (t, ut) = state.withLock { s -> (Task<Void, Error>?, URLSessionTask?) in
            s.cancelled = true
            return (s.task, s.urlTask)
        }
        ut?.cancel()
        t?.cancel()
    }
}

private final class AcceptedHTTPFlag: Sendable {
    private let accepted = Mutex(false)

    func markAccepted() {
        accepted.withLock { $0 = true }
    }

    var isAccepted: Bool {
        accepted.withLock { $0 }
    }
}

public enum LLMClient {
    public static let standardIdleTimeoutSeconds: TimeInterval = 45
    public static let extendedIdleTimeoutSeconds: TimeInterval = 120
    public static let maxRetryAfterWaitSeconds: TimeInterval = 5.0

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    public static func resolvedIdleTimeout(for request: LLMChatRequest) -> TimeInterval {
        if let custom = request.idleTimeoutSeconds, custom > 0 {
            return min(max(custom, 0.05), 3600)
        }
        let needsExtended = request.supportsReasoning
            || ModelSpec.inferReasoningSupport(modelID: request.modelID)
            || NetworkLocation.isLocalOrPrivate(baseURL: request.baseURL)
        return needsExtended ? extendedIdleTimeoutSeconds : standardIdleTimeoutSeconds
    }

    public static func streamChat(_ request: LLMChatRequest, consentDefaults: UserDefaults = AppCompliance.consentDefaults) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        do { try AppCompliance.requireConsent(defaults: consentDefaults) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
        var checked = request
        nonisolated(unsafe) let defaults = consentDefaults
        let validate = request.validateBeforeSending
        checked.validateBeforeSending = {
            try AppCompliance.requireConsent(defaults: defaults)
            try validate?()
        }
        return startStream(checked, session: session)
    }

    private static func hydrateCASAttachmentsIfNeeded(_ request: LLMChatRequest) -> LLMChatRequest {
        let needsHydration = request.messages.contains { msg in
            msg.attachments.contains {
                ($0.dataBase64 == nil && $0.blobDigest != nil)
                    || ($0.extractedText == nil && $0.extractedTextDigest != nil)
            }
        }
        guard needsHydration else { return request }
        let hydratedMessages = request.messages.map { msg in
            LLMPromptMessage(
                role: msg.role,
                content: msg.content,
                reasoningContent: msg.reasoningContent,
                thinkingBlocks: msg.thinkingBlocks,
                responsesToolOutput: msg.responsesToolOutput,
                attachments: msg.attachments.map { $0.hydratedForRequest(from: .shared) },
                toolCalls: msg.toolCalls,
                toolCallID: msg.toolCallID,
                toolName: msg.toolName
            )
        }
        var copy = LLMChatRequest(
            providerName: request.providerName,
            protocolType: request.protocolType,
            baseURL: request.baseURL,
            apiKey: request.apiKey,
            apiKeys: request.apiKeys,
            customHeaders: request.customHeaders,
            modelID: request.modelID,
            supportsReasoning: request.supportsReasoning,
            systemPrompt: request.systemPrompt,
            messages: hydratedMessages,
            temperature: request.temperature,
            topP: request.topP,
            maxOutputTokens: request.maxOutputTokens,
            enableThinking: request.enableThinking,
            thinkingBudgetTokens: request.thinkingBudgetTokens,
            enablePromptCaching: request.enablePromptCaching,
            enableNativeSearch: request.enableNativeSearch,
            idleTimeoutSeconds: request.idleTimeoutSeconds,
            tools: request.tools
        )
        copy.outputSchema = request.outputSchema
        copy.wantsImage = request.wantsImage
        copy.validateBeforeSending = request.validateBeforeSending
        return copy
    }

    private static func startStream(_ request: LLMChatRequest, session: URLSession) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let needsAsyncPrep = request.messages.contains { !$0.attachments.isEmpty }
        guard needsAsyncPrep else {
            return dispatchAdapterStream(request, session: session)
        }
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                var remaining = 2 * MessageAttachment.maximumEncodedBytesPerMessage
                for message in request.messages {
                    guard let size = MessageAttachment.encodedPayloadSize(message.attachments, in: .shared), size <= remaining else {
                        continuation.finish(throwing: LLMError.apiError(String(localized: "附件总量过大，请减少附件后重试。")))
                        return
                    }
                    remaining -= size
                }
                let hydratedRequest = hydrateCASAttachmentsIfNeeded(request)
                let inner = dispatchAdapterStream(hydratedRequest, session: session)
                do {
                    for try await event in inner {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func dispatchAdapterStream(_ hydratedRequest: LLMChatRequest, session: URLSession) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        switch hydratedRequest.protocolType {
        case .openAICompatible:
            return OpenAICompatibleAdapter.streamChat(hydratedRequest, session: session)
        case .openAIResponses:
            return OpenAIResponsesAdapter.streamChat(hydratedRequest, session: session)
        case .anthropic:
            return AnthropicAdapter.streamChat(hydratedRequest, session: session)
        case .gemini:
            return GeminiAdapter.streamChat(hydratedRequest, session: session)
        }
    }

    public static func buildPingRequest(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil
    ) -> LLMChatRequest {
        let effectiveReasoning = supportsReasoning || ModelSpec.inferReasoningSupport(modelID: modelID)
        return LLMChatRequest(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            modelID: modelID,
            supportsReasoning: effectiveReasoning,
            systemPrompt: "",
            messages: [
                LLMPromptMessage(role: .user, content: "Reply with: OK", attachments: [])
            ],
            temperature: nil,
            topP: 1.0,
            maxOutputTokens: effectiveReasoning ? 1024 : 64,
            enableThinking: false,
            thinkingBudgetTokens: 1024,
            idleTimeoutSeconds: idleTimeoutSeconds
        )
    }

    /// Sends a minimal 1-turn probe request to verify credentials/endpoint and measure TTFT.
    public static func pingModel(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil,
        session customSession: URLSession? = nil
    ) async throws -> LLMPingResult {
        let req = buildPingRequest(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            modelID: modelID,
            supportsReasoning: supportsReasoning,
            idleTimeoutSeconds: idleTimeoutSeconds
        )

        let start = ContinuousClock.now
        var firstMs: Int?
        var sawOutput = false
        var visibleCharacters = 0
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var cacheWriteTokens: Int?
        var providerCostUSD: Double?

        // The user explicitly requested this fixed probe; it has no conversation data.
        streamLoop: for try await event in startStream(req, session: customSession ?? session) {
            switch event {
            case .reasoningDelta(let r) where !r.isEmpty:
                if firstMs == nil { firstMs = elapsedMs(since: start) }
                sawOutput = true
            case .thinkingBlock:
                if firstMs == nil { firstMs = elapsedMs(since: start) }
                sawOutput = true
            case .contentDelta(let c) where !c.isEmpty:
                if firstMs == nil { firstMs = elapsedMs(since: start) }
                sawOutput = true
                visibleCharacters += c.count
                if visibleCharacters >= 32 {
                    break streamLoop
                }
            case .usage(let prompt, let completion):
                if let valid = LLMUsage.valid(prompt) { promptTokens = valid }
                if let valid = LLMUsage.valid(completion) { completionTokens = valid }
            case .cacheUsage(let cached, let write):
                if let valid = LLMUsage.valid(cached) { cachedTokens = valid }
                if let valid = LLMUsage.valid(write) { cacheWriteTokens = valid }
            case .providerCost(let cost):
                providerCostUSD = PricingValidation.validPrice(cost)
            default:
                break
            }
        }

        let total = elapsedMs(since: start)
        guard sawOutput else { throw LLMError.emptyResponse }
        return LLMPingResult(
            modelID: modelID,
            ttftMs: firstMs ?? total,
            totalMs: total,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedTokens: cachedTokens,
            cacheWriteTokens: cacheWriteTokens,
            providerCostUSD: providerCostUSD
        )
    }

    public static func fetchModels(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        keyRouter: APIKeyPoolRouter = .shared,
        session customSession: URLSession? = nil
    ) async throws -> [ModelSpec] {
        let endpoint = try EndpointResolver.modelsEndpoint(baseURL: baseURL, protocolType: protocolType)
        guard ["http", "https"].contains(endpoint.scheme?.lowercased() ?? ""),
              !NetworkLocation.isInsecureServiceURL(baseURL) else {
            throw LLMError.invalidURL(baseURL)
        }
        let orderedKeys = try keyRouter.orderedKeys(
            from: [apiKey] + apiKeys,
            protocolType: protocolType,
            baseURL: baseURL
        )
        let activeSession = customSession ?? session
        var lastError: Error?

        for (index, candidateKey) in orderedKeys.prefix(4).enumerated() {
            do {
                let specs: [ModelSpec]
                switch protocolType {
                case .openAICompatible, .openAIResponses:
                    specs = try await OpenAICompatibleAdapter.fetchModels(
                        baseURL: baseURL,
                        apiKey: candidateKey,
                        customHeaders: customHeaders,
                        session: activeSession
                    )
                case .anthropic:
                    specs = try await AnthropicAdapter.fetchModels(
                        baseURL: baseURL,
                        apiKey: candidateKey,
                        customHeaders: customHeaders,
                        session: activeSession
                    )
                case .gemini:
                    specs = try await GeminiAdapter.fetchModels(
                        baseURL: baseURL,
                        apiKey: candidateKey,
                        customHeaders: customHeaders,
                        session: activeSession
                    )
                }
                keyRouter.markHealthy(key: candidateKey, protocolType: protocolType, baseURL: baseURL)
                return specs
            } catch LLMError.httpError(let code, let msg) where [401, 402, 403, 429].contains(code) {
                if orderedKeys.count > 1 {
                    keyRouter.markUnhealthy(key: candidateKey, protocolType: protocolType, baseURL: baseURL, statusCode: code)
                }
                let err = LLMError.httpError(code, msg)
                if index + 1 < min(orderedKeys.count, 4) {
                    lastError = err
                    continue
                }
                throw err
            } catch {
                throw error
            }
        }
        throw lastError ?? LLMError.emptyResponse
    }

    // MARK: - Unified Resilient Streaming Transport

    public static func streamWithResilience<State: Sendable>(
        request: LLMChatRequest,
        initialState: State,
        capabilityCache: GatewayCapabilityCache,
        keyRouter: APIKeyPoolRouter = .shared,
        session: URLSession,
        buildURLRequest: @escaping @Sendable (String, State) throws -> URLRequest,
        degradeOn400: @escaping @Sendable (Int, String, inout State, inout Set<GatewayUnsupportedFeature>) -> Bool,
        consumeStream: @escaping @Sendable (
            URLSession.AsyncBytes,
            URLResponse,
            @escaping @Sendable () -> Void,
            AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
        ) async throws -> Void
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let outerTask = Task {
                do {
                    guard !NetworkLocation.isInsecureServiceURL(request.baseURL) else {
                        throw LLMError.invalidURL(request.baseURL)
                    }
                    var state = initialState
                    var newlyDisabled = Set<GatewayUnsupportedFeature>()
                    let orderedKeys = try keyRouter.orderedKeys(
                        from: [request.apiKey] + request.apiKeys,
                        protocolType: request.protocolType,
                        baseURL: request.baseURL
                    )
                    var keyIndex = 0
                    var keyRotationsUsed = 0
                    var transientRetriesUsed = 0
                    var degradeRetriesUsed = 0
                    let idleTimeout = resolvedIdleTimeout(for: request)

                    while true {
                        try Task.checkCancellation()
                        let activeKey = orderedKeys[keyIndex]
                        let currentState = state
                        var urlRequest = try buildURLRequest(activeKey, currentState)
                        urlRequest.timeoutInterval = idleTimeout

                        try await request.validateBeforeSending?()

                        let cancelBox = AttemptCancellationBox()
                        let acceptedFlag = AcceptedHTTPFlag()
                        let watchdog = StreamIdleWatchdog(timeoutSeconds: idleTimeout) {
                            cancelBox.cancel()
                        }

                        do {
                            let attemptTask = Task<Void, Error> {
                                let (bytes, response) = try await session.bytes(
                                    for: urlRequest,
                                    delegate: SameOriginRedirectDelegate.shared
                                )
                                cancelBox.bind(urlTask: bytes.task)
                                defer { bytes.task.cancel() }
                                watchdog.touch()
                                try await validateHTTPResponseWithMetadata(response, bytes: bytes)
                                acceptedFlag.markAccepted()
                                watchdog.touch()
                                try await consumeStream(bytes, response, { watchdog.touch() }, continuation)
                            }
                            cancelBox.bind(task: attemptTask)
                            defer { watchdog.stop() }

                            try await withTaskCancellationHandler {
                                try await attemptTask.value
                            } onCancel: {
                                cancelBox.cancel()
                            }

                            keyRouter.markHealthy(
                                key: activeKey,
                                protocolType: request.protocolType,
                                baseURL: request.baseURL
                            )
                            if !newlyDisabled.isEmpty {
                                capabilityCache.markUnsupported(
                                    newlyDisabled,
                                    protocolType: request.protocolType,
                                    baseURL: request.baseURL,
                                    modelID: request.modelID
                                )
                            }
                            break
                        } catch let statusErr as LLMHTTPStatusError {
                            watchdog.stop()
                            guard !acceptedFlag.isAccepted else {
                                throw LLMError.httpError(statusErr.statusCode, statusErr.message)
                            }
                            let code = statusErr.statusCode
                            if (400...422).contains(code),
                               degradeRetriesUsed < 6,
                               degradeOn400(code, statusErr.message, &state, &newlyDisabled) {
                                degradeRetriesUsed += 1
                                continuation.yield(.retrying(httpStatus: code))
                                continue
                            }
                            if [401, 402, 403, 429].contains(code) {
                                if orderedKeys.count > 1 {
                                    keyRouter.markUnhealthy(
                                        key: activeKey,
                                        protocolType: request.protocolType,
                                        baseURL: request.baseURL,
                                        statusCode: code,
                                        retryAfter: statusErr.retryAfterSeconds
                                    )
                                }
                                if keyIndex + 1 < orderedKeys.count, keyRotationsUsed < 3 {
                                    keyIndex += 1
                                    keyRotationsUsed += 1
                                    continuation.yield(.retrying(httpStatus: code))
                                    continue
                                }
                            }
                            if [408, 429, 500, 502, 503, 504, 529].contains(code),
                               transientRetriesUsed < 2,
                               let waitSec = transientRetryDelay(
                                   statusCode: code,
                                   retryAfter: statusErr.retryAfterSeconds,
                                   message: statusErr.message
                               ) {
                                if code == 429 {
                                    keyRouter.markUnhealthy(
                                        key: activeKey,
                                        protocolType: request.protocolType,
                                        baseURL: request.baseURL,
                                        statusCode: code,
                                        retryAfter: statusErr.retryAfterSeconds
                                    )
                                }
                                transientRetriesUsed += 1
                                continuation.yield(.retrying(httpStatus: code))
                                let multiplier = transientRetriesUsed == 1 ? 1.0 : 1.8
                                let waitMs = max(1, Int((min(maxRetryAfterWaitSeconds, waitSec * multiplier) * 1000).rounded()))
                                try await Task.sleep(for: .milliseconds(waitMs))
                                continue
                            }
                            throw LLMError.httpError(code, statusErr.message)
                        } catch {
                            let timedOut = watchdog.didExpire && !Task.isCancelled
                            watchdog.stop()
                            if timedOut {
                                throw URLError(.timedOut)
                            }
                            if !acceptedFlag.isAccepted,
                               !Task.isCancelled,
                               transientRetriesUsed < 2,
                               isTransientConnectionDrop(error) {
                                transientRetriesUsed += 1
                                try await Task.sleep(for: .milliseconds(200 * transientRetriesUsed))
                                continue
                            }
                            throw error
                        }
                    }

                    continuation.yield(.done)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                outerTask.cancel()
            }
        }
    }

    public static func transientRetryDelay(
        statusCode: Int,
        retryAfter: TimeInterval?,
        message: String
    ) -> TimeInterval? {
        if let retryAfter {
            guard retryAfter <= maxRetryAfterWaitSeconds else { return nil }
            return max(0.05, retryAfter)
        }
        switch statusCode {
        case 429:
            let lower = message.lowercased()
            let isHardQuota = lower.contains("insufficient_quota")
                || lower.contains("insufficient balance")
                || lower.contains("余额不足")
                || lower.contains("billing")
            return isHardQuota ? nil : 0.8
        case 502, 503, 504, 529:
            return 0.5
        default:
            return nil
        }
    }

    private static func isTransientConnectionDrop(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
    }

    // MARK: - Shared HTTP Utilities

    public static func sanitizedAPIKey(_ raw: String) -> String {
        EndpointRedactor.sanitizedAPIKey(raw)
    }

    public static func isUnrecoverable400(_ lower: String) -> Bool {
        let patterns = [
            "model not exist", "model_not_found", "model not found", "does not exist",
            "no such model", "invalid model", "unknown model", "模型不存在",
            "api key not valid", "invalid_api_key", "incorrect api key", "invalid api key",
            "insufficient_quota", "insufficient balance", "quota exceeded", "余额不足",
            "context_length_exceeded", "maximum context length", "too many tokens",
            "content_policy", "safety"
        ]
        return patterns.contains { lower.contains($0) }
    }

    public static func mentionsNativeSearchIdentifier(_ lower: String) -> Bool {
        let identifiers = [
            "web_search", "google_search", "googlesearch", "url_context", "urlcontext", "grounding"
        ]
        return identifiers.contains { lower.contains($0) }
    }

    public static func isGenericParameterRejection400(_ lower: String) -> Bool {
        let patterns = [
            "unknown", "unrecognized", "unsupported", "unexpected",
            "extra_forbidden", "extra inputs", "additional properties",
            "not permitted", "not allowed", "invalid parameter", "invalid field",
            "invalid request", "bad request", "invalid_argument", "invalid json",
            "参数错误", "不支持", "请求失败（无详细错误信息）", "请求被服务端拒绝"
        ]
        return patterns.contains { lower.contains($0) }
    }

    public static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let dur = start.duration(to: ContinuousClock.now)
        return Int(dur.components.seconds * 1000) + Int(dur.components.attoseconds / 1_000_000_000_000_000)
    }

    public static func applyCustomHeaders(_ headers: [CustomHeader], to urlRequest: inout URLRequest) {
        for header in headers where header.isEnabled {
            let k = header.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty && !(header.isSecret && v.isEmpty) {
                urlRequest.setValue(v, forHTTPHeaderField: k)
            }
        }
    }

    public static func validateHTTPResponseWithMetadata(_ response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let retryAfter = parseRetryAfter(from: http)
            let errorData: Data = await withTaskGroup(of: Data?.self) { group in
                group.addTask {
                    var buf = Data()
                    do {
                        for try await byte in bytes {
                            buf.append(byte)
                            if buf.count >= 32_768 { break }
                        }
                    } catch {
                        // Keep partial error body
                    }
                    return buf
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return nil
                }
                let first = await group.next() ?? nil
                bytes.task.cancel()
                group.cancelAll()
                return first ?? Data()
            }
            try Task.checkCancellation()
            let message = enrichErrorMessage(extractReadableErrorMessage(from: errorData), response: http)
            throw LLMHTTPStatusError(statusCode: http.statusCode, message: message, retryAfterSeconds: retryAfter)
        }
    }

    public static func validateHTTPResponse(_ response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        do {
            try await validateHTTPResponseWithMetadata(response, bytes: bytes)
        } catch let err as LLMHTTPStatusError {
            throw LLMError.httpError(err.statusCode, err.message)
        }
    }

    public static func parseRetryAfter(from http: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        if let rawMs = http.value(forHTTPHeaderField: "retry-after-ms")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let ms = Double(rawMs), ms.isFinite, ms >= 0 {
            return ms / 1000.0
        }
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let secs = Double(raw), secs.isFinite, secs >= 0 {
            return secs
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return max(0, date.timeIntervalSince(now))
        }
        return nil
    }

    public static func extractRequestID(from http: HTTPURLResponse) -> String? {
        let candidates = ["x-request-id", "request-id", "anthropic-request-id", "x-correlation-id"]
        for header in candidates {
            if let raw = http.value(forHTTPHeaderField: header)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                let safe = raw.filter { ($0.asciiValue ?? 0) >= 0x20 && ($0.asciiValue ?? 0) < 0x7F }
                if !safe.isEmpty {
                    return String(safe.prefix(64))
                }
            }
        }
        return nil
    }

    private static func enrichErrorMessage(_ message: String, response: HTTPURLResponse) -> String {
        guard let reqID = extractRequestID(from: response),
              !message.contains(reqID) else {
            return message
        }
        return "\(message) [Request ID: \(reqID)]"
    }

    public static func redactedEndpointDisplay(_ raw: String) -> String {
        EndpointRedactor.redactedEndpointDisplay(raw)
    }

    public static func redactSecrets(in text: String) -> String {
        EndpointRedactor.redactSecrets(in: text)
    }

    public static func extractReadableErrorMessage(from data: Data) -> String {
        guard !data.isEmpty else { return String(localized: "请求失败（无详细错误信息）") }
        if let parsed = try? JSONSerialization.jsonObject(with: data) {
            if let dict = parsed as? [String: Any],
               let extracted = extractMessage(fromErrorDict: dict) {
                return redactSecrets(in: String(extracted.prefix(600)))
            }
            if let arr = parsed as? [[String: Any]],
               let first = arr.first,
               let extracted = extractMessage(fromErrorDict: first) {
                return redactSecrets(in: String(extracted.prefix(600)))
            }
        }
        let raw = String(decoding: data.prefix(600), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? String(localized: "请求被服务端拒绝") : redactSecrets(in: String(raw.prefix(600)))
    }

    private static func extractMessage(fromErrorDict json: [String: Any]) -> String? {
        if let errDict = json["error"] as? [String: Any] {
            if let msg = errDict["message"] as? String, !msg.isEmpty { return msg }
            if let msg = errDict["msg"] as? String, !msg.isEmpty { return msg }
            if let detail = errDict["detail"] as? String, !detail.isEmpty { return detail }
        }
        if let errStr = json["error"] as? String, !errStr.isEmpty {
            return errStr
        }
        if let msg = json["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let msg = json["msg"] as? String, !msg.isEmpty {
            return msg
        }
        if let detail = json["detail"] as? String, !detail.isEmpty {
            return detail
        }
        if let detailList = json["detail"] as? [[String: Any]], !detailList.isEmpty {
            let parts = detailList.prefix(3).compactMap { item -> String? in
                let msg = (item["msg"] as? String) ?? (item["message"] as? String) ?? ""
                let loc = (item["loc"] as? [Any])?.map { "\($0)" }.joined(separator: ".") ?? ""
                if !loc.isEmpty && !msg.isEmpty { return "\(loc): \(msg)" }
                if !msg.isEmpty { return msg }
                return loc.isEmpty ? nil : loc
            }
            if !parts.isEmpty {
                return parts.joined(separator: "; ")
            }
        }
        return nil
    }

    public static func composeTextWithDocuments(text: String, attachments: [MessageAttachment], includePDFText: Bool) -> String {
        var blocks: [String] = []
        for item in attachments where item.kind == .document {
            if item.mimeType == "application/pdf" && !includePDFText && item.dataBase64 != nil {
                continue
            }
            let safeName = xmlEscapedAttribute(item.fileName)
            if let extracted = item.extractedText, !extracted.isEmpty {
                let safeBody = extracted.replacingOccurrences(
                    of: "</attachment>",
                    with: "<\\/attachment>",
                    options: .caseInsensitive
                )
                blocks.append("<attachment name=\"\(safeName)\">\n\(safeBody)\n</attachment>")
            } else {
                blocks.append(String(localized: "[附件: \(item.fileName) (\(item.formattedSize))]"))
            }
        }
        if !text.isEmpty {
            blocks.append(text)
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func xmlEscapedAttribute(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    public static func sanitizeToolHistory(_ messages: [LLMPromptMessage]) -> [LLMPromptMessage] {
        var result: [LLMPromptMessage] = []
        var index = 0
        while index < messages.count {
            let msg = messages[index]
            if msg.role == .tool {
                index += 1
                continue
            }
            if msg.role == .assistant && !msg.toolCalls.isEmpty {
                var nextIdx = index + 1
                var toolResponses: [LLMPromptMessage] = []
                while nextIdx < messages.count && messages[nextIdx].role == .tool {
                    toolResponses.append(messages[nextIdx])
                    nextIdx += 1
                }
                if toolResponses.isEmpty {
                    if !msg.content.isEmpty || !msg.reasoningContent.isEmpty || !msg.attachments.isEmpty {
                        result.append(LLMPromptMessage(
                            role: .assistant,
                            content: msg.content.isEmpty ? "..." : msg.content,
                            reasoningContent: msg.reasoningContent,
                            thinkingBlocks: [],
                            attachments: msg.attachments,
                            toolCalls: []
                        ))
                    }
                    index = nextIdx
                    continue
                }

                result.append(msg)
                var remainingResponses = toolResponses
                for call in msg.toolCalls {
                    if let matchPos = remainingResponses.firstIndex(where: { $0.toolCallID == call.id }) {
                        result.append(remainingResponses.remove(at: matchPos))
                    } else if let namePos = remainingResponses.firstIndex(where: { ($0.toolCallID ?? "").isEmpty && $0.toolName == call.name }) {
                        let matched = remainingResponses.remove(at: namePos)
                        result.append(LLMPromptMessage(
                            role: .tool,
                            content: matched.content,
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    } else {
                        result.append(LLMPromptMessage(
                            role: .tool,
                            content: #"{"error":"Tool execution was interrupted"}"#,
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    }
                }
                index = nextIdx
                continue
            }
            result.append(msg)
            index += 1
        }
        return result
    }
}

public final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public static let shared = SameOriginRedirectDelegate()

    public static func shouldAllowRedirect(from source: URL?, to next: URL?) -> Bool {
        guard let source, let next,
              let srcScheme = source.scheme?.lowercased(),
              let dstScheme = next.scheme?.lowercased(),
              srcScheme == dstScheme,
              source.host?.lowercased() == next.host?.lowercased(),
              effectivePort(of: source) == effectivePort(of: next) else {
            return false
        }
        return true
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if Self.shouldAllowRedirect(from: response.url, to: request.url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    private static func effectivePort(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

public enum ModelListTransport {
    public static let maximumEntries = 10_000

    public static func json(for request: URLRequest, session: URLSession) async throws -> Any {
        try await readJSON(for: request, session: session, maximumBytes: 4 * 1024 * 1024).value
    }

    private static func readJSON(for request: URLRequest, session: URLSession,
                                 maximumBytes: Int) async throws -> (value: Any, byteCount: Int) {
        try Task.checkCancellation()
        guard maximumBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        var fresh = request
        fresh.cachePolicy = .reloadIgnoringLocalCacheData
        fresh.timeoutInterval = 30
        let data = try await boundedData(for: fresh, session: session, maximumBytes: maximumBytes)
        try validateStructure(data)
        return (try JSONSerialization.jsonObject(with: data), data.count)
    }

    public static func boundedData(for request: URLRequest, session: URLSession, maximumBytes: Int) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request, delegate: SameOriginRedirectDelegate.shared)
        defer { bytes.task.cancel() }
        try await LLMClient.validateHTTPResponse(response, bytes: bytes)
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private static func validateStructure(_ data: Data) throws {
        var depth = 0
        var separators = 0
        var inString = false
        var escaped = false
        for (index, byte) in data.enumerated() {
            if index & 16_383 == 0 { try Task.checkCancellation() }
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                continue
            }
            switch byte {
            case 34: inString = true
            case 91, 123:
                depth += 1
                separators += 1
            case 93, 125:
                depth -= 1
                guard depth >= 0 else { throw URLError(.cannotParseResponse) }
            case 44, 58: separators += 1
            default: break
            }
            guard depth <= 64, separators <= 100_000 else { throw URLError(.dataLengthExceedsMaximum) }
        }
    }

    public static func pages(request: URLRequest, session: URLSession, itemsKey: String, cursorName: String,
                             parse: ([String: Any], [[String: Any]]) throws -> (models: [ModelSpec], next: String?)) async throws -> [ModelSpec] {
        guard let url = request.url else { throw URLError(.badURL) }
        var pageRequest = request
        var models: [ModelSpec] = []
        var ids = Set<String>()
        var cursors = Set<String>()
        var remainingBytes = 12 * 1024 * 1024
        var remainingEntries = maximumEntries
        while true {
            let result = try await readJSON(for: pageRequest, session: session,
                                            maximumBytes: min(remainingBytes, 4 * 1024 * 1024))
            remainingBytes -= result.byteCount
            guard let object = result.value as? [String: Any], let rows = object[itemsKey] as? [Any] else {
                throw URLError(.cannotParseResponse)
            }
            guard rows.count <= remainingEntries else { throw URLError(.dataLengthExceedsMaximum) }
            remainingEntries -= rows.count
            guard let modelRows = rows as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            let page = try parse(object, modelRows)
            models.append(contentsOf: page.models.filter { ids.insert($0.id).inserted })
            guard let cursor = page.next, !cursor.isEmpty else { return models }
            guard cursors.count < 100, cursors.insert(cursor).inserted,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let value = cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) else {
                throw URLError(.cannotParseResponse)
            }
            var items = (components.percentEncodedQueryItems ?? []).filter { $0.name.removingPercentEncoding != cursorName }
            items.append(URLQueryItem(name: cursorName, value: value))
            components.percentEncodedQueryItems = items
            guard let nextURL = components.url else { throw URLError(.badURL) }
            pageRequest.url = nextURL
        }
    }
}
