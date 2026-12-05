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

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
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

public enum LLMHTTPPolicy {
    public static func sanitizedAPIKey(_ raw: String) -> String {
        EndpointRedactor.sanitizedAPIKey(raw)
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
}
