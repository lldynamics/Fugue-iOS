import Foundation
import FugueCore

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

public final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public static let shared = SameOriginRedirectDelegate()

    public static func shouldAllowRedirect(from source: URL?, to next: URL?) -> Bool {
        BoundedHTTPRedirectPolicy.sameOrigin.allowsRedirect(from: source, to: next)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        BoundedHTTPRedirectDelegate.sameOrigin.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }
}

public enum LLMHTTPPolicy {
    public static func sanitizedAPIKey(_ raw: String) -> String {
        EndpointRedactor.sanitizedAPIKey(raw)
    }

    private static let headerNameBytes = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~".utf8)
    private static let transportHeaders: Set<String> = [
        "host", "connection", "content-length", "transfer-encoding", "upgrade",
        "proxy-authorization", "proxy-connection", "te", "trailer", "keep-alive"
    ]

    public static func applyCustomHeaders(_ headers: [CustomHeader], to urlRequest: inout URLRequest) {
        for header in headers where header.isEnabled {
            let name = header.key.trimmingCharacters(in: .whitespaces)
            let normalized = name.lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy(headerNameBytes.contains),
                  !transportHeaders.contains(normalized),
                  header.value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { continue }
            // Some gateways authenticate exclusively with a custom header. Preserve that
            // mode while preventing an override of the credential bound to this request.
            if ["authorization", "x-api-key", "x-goog-api-key"].contains(normalized),
               let bound = urlRequest.value(forHTTPHeaderField: name), !bound.isEmpty { continue }
            let value = header.value.trimmingCharacters(in: .whitespaces)
            if !header.isSecret || !value.isEmpty {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
        }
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

    public static func validateHTTPResponseWithMetadata(
        _ response: URLResponse,
        bytes: URLSession.AsyncBytes
    ) async throws {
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

    public static func validateHTTPResponse(
        _ response: URLResponse,
        bytes: URLSession.AsyncBytes
    ) async throws {
        do {
            try await validateHTTPResponseWithMetadata(response, bytes: bytes)
        } catch let err as LLMHTTPStatusError {
            throw LLMError.httpError(err.statusCode, err.message)
        }
    }

    public static func validateHTTPResponse(
        _ response: HTTPURLResponse,
        errorData: Data
    ) throws {
        guard (200..<300).contains(response.statusCode) else {
            let message = enrichErrorMessage(extractReadableErrorMessage(from: errorData), response: response)
            throw LLMError.httpError(response.statusCode, message)
        }
    }

    public static func readNonStreamingData<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        maximumBytes: Int = 16 * 1024 * 1024,
        onActivity: @escaping @Sendable () -> Void
    ) async throws -> Data where Bytes.Element == UInt8 {
        var fullData = Data()
        fullData.reserveCapacity(min(maximumBytes, 16_384))
        var bytesSinceTouch = 0
        for try await b in bytes {
            fullData.append(b)
            guard fullData.count <= maximumBytes else { throw LLMError.interruptedStream }
            if fullData.count <= 4096 || bytesSinceTouch >= 256 {
                try Task.checkCancellation()
                bytesSinceTouch = 0
                onActivity()
            } else {
                bytesSinceTouch += 1
            }
        }
        try Task.checkCancellation()
        onActivity()
        return fullData
    }

    public static func makeStreamingPOSTRequest(
        for request: LLMChatRequest,
        protocolType: APIProtocolType,
        authHeader: (field: String, value: String)?,
        extraHeaders: [(String, String)] = [],
        body: [String: Any]
    ) throws -> URLRequest {
        let url = try EndpointResolver.chatEndpoint(
            baseURL: request.baseURL,
            protocolType: protocolType,
            modelID: request.modelID
        )
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (field, value) in extraHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: field)
        }
        if let authHeader, !authHeader.value.isEmpty {
            urlRequest.setValue(authHeader.value, forHTTPHeaderField: authHeader.field)
        }
        applyCustomHeaders(request.customHeaders, to: &urlRequest)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    public static func consumeNonStreamingJSONIfNeeded(
        bytes: URLSession.AsyncBytes,
        response: URLResponse,
        maximumBytes: Int = 16 * 1024 * 1024,
        onActivity: @escaping @Sendable () -> Void,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation,
        handle: (Data) throws -> Void
    ) async throws -> Bool {
        let contentType = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.contains("application/json"), !contentType.contains("event-stream") else {
            return false
        }
        continuation.yield(.nonStreamingResponse)
        let fullData = try await readNonStreamingData(bytes, maximumBytes: maximumBytes, onActivity: onActivity)
        try handle(fullData)
        return true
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
        if let date = HTTPDateParser.parseRFC1123(raw) {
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

    public static func makeModelsGETRequest(
        baseURL: String,
        protocolType: APIProtocolType,
        authHeader: (String, String)? = nil,
        extraHeaders: [(String, String)] = [],
        customHeaders: [CustomHeader]
    ) throws -> URLRequest {
        let url = try EndpointResolver.modelsEndpoint(baseURL: baseURL, protocolType: protocolType)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (name, value) in extraHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if let authHeader {
            req.setValue(authHeader.1, forHTTPHeaderField: authHeader.0)
        }
        applyCustomHeaders(customHeaders, to: &req)
        return req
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

    private static func firstNonEmpty(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func extractMessage(fromErrorDict json: [String: Any]) -> String? {
        if let errDict = json["error"] as? [String: Any],
           let found = firstNonEmpty(errDict, keys: ["message", "msg", "detail"]) {
            return found
        }
        if let found = firstNonEmpty(json, keys: ["error", "message", "msg", "detail"]) {
            return found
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
}
