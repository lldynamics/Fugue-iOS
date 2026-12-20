import Foundation
import FugueCore
import Synchronization

private final class AttemptCancellationBox: Sendable {
    private struct BoxState: Sendable {
        var task: Task<Void, Error>?
        var urlTask: URLSessionTask?
        var cancelled = false
    }

    private let state = Mutex(BoxState())

    func bind(task: Task<Void, Error>) {
        if state.withLock({ s in s.task = task; return s.cancelled }) { task.cancel() }
    }

    func bind(urlTask: URLSessionTask) {
        if state.withLock({ s in s.urlTask = urlTask; return s.cancelled }) { urlTask.cancel() }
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
    func markAccepted() { accepted.withLock { $0 = true } }
    var isAccepted: Bool { accepted.withLock { $0 } }
}

public enum LLMResilienceExecutor {
    public static let standardIdleTimeoutSeconds: TimeInterval = 45
    public static let extendedIdleTimeoutSeconds: TimeInterval = 120
    public static let maxRetryAfterWaitSeconds: TimeInterval = 5.0

    public static func resolvedIdleTimeout(for request: LLMChatRequest) -> TimeInterval {
        if let custom = request.idleTimeoutSeconds, custom > 0 {
            return min(max(custom, 0.05), 3600)
        }
        let needsExtended = request.supportsReasoning
            || ModelSpec.inferReasoningSupport(modelID: request.modelID)
            || NetworkLocation.isLocalOrPrivate(baseURL: request.baseURL)
        return needsExtended ? extendedIdleTimeoutSeconds : standardIdleTimeoutSeconds
    }

    public static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let dur = start.duration(to: ContinuousClock.now)
        return Int(dur.components.seconds * 1000) + Int(dur.components.attoseconds / 1_000_000_000_000_000)
    }

    private static let hardQuotaPhrases = ["insufficient_quota", "insufficient balance", "余额不足", "billing"]
    private static let keyRotationStatusCodes: Set<Int> = [401, 402, 403, 429]
    private static let transientRetryStatusCodes: Set<Int> = [429, 500, 502, 503, 529]

    public static func transientRetryDelay(
        statusCode: Int,
        retryAfter: TimeInterval?,
        message: String
    ) -> TimeInterval? {
        guard transientRetryStatusCodes.contains(statusCode) else { return nil }
        if statusCode == 429 && hardQuotaPhrases.contains(where: message.lowercased().contains) { return nil }
        if let retryAfter {
            guard retryAfter <= maxRetryAfterWaitSeconds else { return nil }
            return max(0.05, retryAfter)
        }
        switch statusCode {
        case 429:
            return 0.8
        case 500, 502, 503, 529:
            return 0.5
        default:
            return nil
        }
    }

    private static func isTransientConnectionDrop(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
    }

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
                    guard !NetworkLocation.isInsecureModelServiceURL(request.baseURL) else {
                        throw LLMError.invalidURL(request.baseURL)
                    }
                    var state = initialState
                    var newlyDisabled = Set<GatewayUnsupportedFeature>()
                    let isPlan = request.chatGPTPlanToken != nil
                    if isPlan {
                        guard request.protocolType == .openAIResponses, request.baseURL == "https://api.openai.com/v1",
                              request.customHeaders.isEmpty, request.apiKey.isEmpty, request.apiKeys.isEmpty else {
                            throw LLMError.unavailableModel
                        }
                    }
                    let orderedKeys = isPlan ? [""] : try keyRouter.orderedKeys(
                        from: [request.apiKey] + request.apiKeys,
                        protocolType: request.protocolType,
                        baseURL: request.baseURL
                    )
                    var keyIndex = 0
                    var keyRotationsUsed = 0
                    var retriedPlanAuthorization = false
                    var rejectedPlanToken: String?
                    var transientRetriesUsed = 0
                    var retriesRemaining = 5
                    let idleTimeout = resolvedIdleTimeout(for: request)

                    func markUnhealthy(key: String, statusCode: Int, retryAfter: TimeInterval?) {
                        keyRouter.markUnhealthy(
                            key: key, protocolType: request.protocolType, baseURL: request.baseURL,
                            statusCode: statusCode, retryAfter: retryAfter
                        )
                    }

                    while true {
                        try Task.checkCancellation()
                        let activeKey = orderedKeys[keyIndex]
                        let currentState = state
                        var urlRequest = try buildURLRequest(activeKey, currentState)
                        urlRequest.timeoutInterval = idleTimeout

                        try await request.validateBeforeSending?()

                        var sentPlanToken: String?
                        if let planToken = request.chatGPTPlanToken {
                            guard urlRequest.url?.absoluteString == "https://api.openai.com/v1/responses" else { throw LLMError.unavailableModel }
                            let token = try await planToken(rejectedPlanToken)
                            rejectedPlanToken = nil
                            sentPlanToken = token
                            try await request.validateBeforeSending?()
                            try Task.checkCancellation()
                            urlRequest.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                        }

                        let cancelBox = AttemptCancellationBox()
                        let acceptedFlag = AcceptedHTTPFlag()
                        let attemptStartedAt = ContinuousClock.now
                        let watchdog = StreamIdleWatchdog(timeoutSeconds: idleTimeout) { cancelBox.cancel() }

                        do {
                            let attemptTask = Task<Void, Error> {
                                let (bytes, response) = try await session.bytes(
                                    for: urlRequest, delegate: isPlan ? BoundedHTTPRedirectDelegate.disallow : BoundedHTTPRedirectDelegate.sameOrigin
                                )
                                cancelBox.bind(urlTask: bytes.task)
                                defer { bytes.task.cancel() }
                                watchdog.touch()
                                try await LLMHTTPPolicy.validateHTTPResponseWithMetadata(response, bytes: bytes)
                                acceptedFlag.markAccepted()
                                watchdog.touch()
                                try await consumeStream(bytes, response, { watchdog.touch() }, continuation)
                            }
                            cancelBox.bind(task: attemptTask)
                            defer { watchdog.stop() }

                            try await withTaskCancellationHandler { try await attemptTask.value } onCancel: { cancelBox.cancel() }

                            keyRouter.markHealthy(key: activeKey, protocolType: request.protocolType, baseURL: request.baseURL)
                            if !newlyDisabled.isEmpty {
                                capabilityCache.markUnsupported(
                                    newlyDisabled, protocolType: request.protocolType,
                                    baseURL: request.baseURL, modelID: request.modelID, chatGPTPlan: isPlan
                                )
                            }
                            break
                        } catch let statusErr as LLMHTTPStatusError {
                            watchdog.stop()
                            guard !acceptedFlag.isAccepted else {
                                throw LLMError.httpError(statusErr.statusCode, statusErr.message)
                            }
                            let code = statusErr.statusCode
                            if orderedKeys.count > 1, Self.keyRotationStatusCodes.contains(code) {
                                markUnhealthy(key: activeKey, statusCode: code, retryAfter: statusErr.retryAfterSeconds)
                            }
                            guard retriesRemaining > 0 else { throw LLMError.httpError(code, statusErr.message) }
                            retriesRemaining -= 1
                            if code == 401, let sentPlanToken, !retriedPlanAuthorization {
                                retriedPlanAuthorization = true
                                rejectedPlanToken = sentPlanToken
                                continuation.yield(.retrying(httpStatus: code))
                                continue
                            }
                            if code == 400 || code == 422,
                               degradeOn400(code, statusErr.message, &state, &newlyDisabled) {
                                continuation.yield(.retrying(httpStatus: code))
                                continue
                            }
                            if Self.keyRotationStatusCodes.contains(code) {
                                if keyIndex + 1 < orderedKeys.count, keyRotationsUsed < 3 {
                                    keyIndex += 1
                                    keyRotationsUsed += 1
                                    continuation.yield(.retrying(httpStatus: code))
                                    continue
                                }
                            }
                            if Self.transientRetryStatusCodes.contains(code), transientRetriesUsed < 2,
                               code != 429 || orderedKeys.count == 1,
                               let waitSec = transientRetryDelay(
                                   statusCode: code, retryAfter: statusErr.retryAfterSeconds, message: statusErr.message
                               ) {
                                if code == 429 {
                                    markUnhealthy(key: activeKey, statusCode: code, retryAfter: statusErr.retryAfterSeconds)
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
                            if timedOut { throw URLError(.timedOut) }
                            if !acceptedFlag.isAccepted, !Task.isCancelled,
                               retriesRemaining > 0, transientRetriesUsed < 2, isTransientConnectionDrop(error),
                               attemptStartedAt.duration(to: .now) < .seconds(2) {
                                retriesRemaining -= 1
                                transientRetriesUsed += 1
                                continuation.yield(.retrying(httpStatus: 0))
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
}
