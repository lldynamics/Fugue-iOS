import Foundation
import Synchronization

public enum BoundedHTTPDataError: Error, Equatable, Sendable {
    case payloadTooLarge
    case nonHTTPResponse
}

public enum BoundedHTTPRedirectPolicy: Sendable {
    /// Rejects all HTTP redirects and returns the 3xx response directly to the caller.
    case disallow
    /// Follows redirects only when scheme, lowercased host, and effective port match.
    case sameOrigin

    public func allowsRedirect(from source: URL?, to next: URL?) -> Bool {
        switch self {
        case .disallow:
            return false
        case .sameOrigin:
            guard let source, let next,
                  let srcScheme = source.scheme?.lowercased(),
                  let dstScheme = next.scheme?.lowercased(),
                  srcScheme == dstScheme,
                  let srcHost = source.host?.lowercased(), !srcHost.isEmpty,
                  let dstHost = next.host?.lowercased(), !dstHost.isEmpty,
                  srcHost == dstHost,
                  let srcPort = Self.effectivePort(of: source),
                  let dstPort = Self.effectivePort(of: next),
                  srcPort == dstPort else {
                return false
            }
            return true
        }
    }

    private static func effectivePort(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return nil
        }
    }
}

/// Shared URLSessionTaskDelegate enforcing `BoundedHTTPRedirectPolicy`.
public final class BoundedHTTPRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public static let disallow = BoundedHTTPRedirectDelegate(policy: .disallow)
    public static let sameOrigin = BoundedHTTPRedirectDelegate(policy: .sameOrigin)

    public let policy: BoundedHTTPRedirectPolicy

    public init(policy: BoundedHTTPRedirectPolicy) {
        self.policy = policy
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(policy.allowsRedirect(from: response.url, to: request.url) ? request : nil)
    }
}

/// Thread-safe reusable HTTP date parser and RFC 1123 formatter.
public enum HTTPDateParser {
    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    private static let rfc1123Formatter: Mutex<DateFormatter> = Mutex(
        makeFormatter("EEE, dd MMM yyyy HH:mm:ss zzz")
    )

    private static let rfc1123GMTFormatter: Mutex<DateFormatter> = Mutex(
        makeFormatter("EEE, dd MMM yyyy HH:mm:ss 'GMT'")
    )

    private static let fallbackFormatters: Mutex<[DateFormatter]> = Mutex([
        makeFormatter("EEEE, dd-MMM-yy HH:mm:ss zzz"),
        makeFormatter("EEE MMM d HH:mm:ss yyyy"),
        makeFormatter("EEE MMM  d HH:mm:ss yyyy")
    ])

    public static func parseRFC1123(_ raw: String) -> Date? {
        rfc1123Formatter.withLock { $0.date(from: raw) }
    }

    public static func parseHTTPDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = parseRFC1123(trimmed) {
            return date
        }
        return fallbackFormatters.withLock { formatters in
            for formatter in formatters {
                if let date = formatter.date(from: trimmed) {
                    return date
                }
            }
            return nil
        }
    }

    public static func formatRFC1123(_ date: Date) -> String {
        rfc1123GMTFormatter.withLock { $0.string(from: date) }
    }
}

/// Chunked, memory-bounded HTTP response reader backed by `URLSessionDataDelegate`.
///
/// Replaces per-byte `URLSession.AsyncBytes` iteration loops so multi-megabyte responses
/// (TTS audio, embeddings, web pages, model catalogs) accumulate in
/// native `Data` chunks while enforcing strict byte limits, redirect policies, and task
/// cancellation.
public enum BoundedHTTPDataReader {
    public static func data(
        for request: URLRequest,
        session: URLSession,
        maxBytes: Int,
        errorMaxBytes: Int = 32_768,
        truncateErrorBody: Bool = true,
        redirectPolicy: BoundedHTTPRedirectPolicy = .disallow,
        uploadFile: URL? = nil,
        validateResponse: (@Sendable (HTTPURLResponse) throws -> Void)? = nil,
        validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)? = nil,
        onBytesTransferred: (@Sendable (_ sent: Int64, _ received: Int64) -> Void)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        try Task.checkCancellation()
        let delegate = BoundedDataDelegate(
            maxBytes: max(0, maxBytes),
            errorMaxBytes: max(0, errorMaxBytes),
            truncateErrorBody: truncateErrorBody,
            redirectPolicy: redirectPolicy,
            validateResponse: validateResponse,
            validate2xxResponse: validate2xxResponse,
            onBytesTransferred: onBytesTransferred
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task: URLSessionDataTask = if let uploadFile {
                    session.uploadTask(with: request, fromFile: uploadFile)
                } else {
                    session.dataTask(with: request)
                }
                task.delegate = delegate
                if delegate.start(continuation: continuation, task: task) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<(data: Data, response: HTTPURLResponse), Error>?
        var task: URLSessionDataTask?
        var httpResponse: HTTPURLResponse?
        var is2xx = false
        var activeLimit = 0
        var buffer = Data()
        var terminalError: Error?
        var completedEarlyWithErrorBody = false
        var cancelledByCaller = false
        var finished = false
    }

    private let maxBytes: Int
    private let errorMaxBytes: Int
    private let truncateErrorBody: Bool
    private let redirectPolicy: BoundedHTTPRedirectPolicy
    private let validateResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    private let validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    private let onBytesTransferred: (@Sendable (_ sent: Int64, _ received: Int64) -> Void)?
    private let state = Mutex(State())

    init(
        maxBytes: Int,
        errorMaxBytes: Int,
        truncateErrorBody: Bool,
        redirectPolicy: BoundedHTTPRedirectPolicy,
        validateResponse: (@Sendable (HTTPURLResponse) throws -> Void)?,
        validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)?,
        onBytesTransferred: (@Sendable (_ sent: Int64, _ received: Int64) -> Void)?
    ) {
        self.maxBytes = maxBytes
        self.errorMaxBytes = errorMaxBytes
        self.truncateErrorBody = truncateErrorBody
        self.redirectPolicy = redirectPolicy
        self.validateResponse = validateResponse
        self.validate2xxResponse = validate2xxResponse
        self.onBytesTransferred = onBytesTransferred
    }

    func start(
        continuation: CheckedContinuation<(data: Data, response: HTTPURLResponse), Error>,
        task: URLSessionDataTask
    ) -> Bool {
        let alreadyCancelled: Bool = state.withLock { s in
            if s.cancelledByCaller || s.finished {
                s.finished = true
                return true
            }
            s.continuation = continuation
            s.task = task
            return false
        }
        if alreadyCancelled {
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return false
        }
        return true
    }

    func cancel() {
        let pending: (CheckedContinuation<(data: Data, response: HTTPURLResponse), Error>?, URLSessionDataTask?) =
            state.withLock { s in
                s.cancelledByCaller = true
                let task = s.task
                s.task = nil
                guard !s.finished else { return (nil, task) }
                s.finished = true
                s.buffer.removeAll(keepingCapacity: false)
                let cont = s.continuation
                s.continuation = nil
                return (cont, task)
            }
        pending.1?.cancel()
        pending.0?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if redirectPolicy.allowsRedirect(from: response.url, to: request.url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            state.withLock { $0.terminalError = BoundedHTTPDataError.nonHTTPResponse }
            completionHandler(.cancel)
            return
        }

        if let validateResponse {
            do {
                try validateResponse(http)
            } catch {
                state.withLock { $0.terminalError = error }
                completionHandler(.cancel)
                return
            }
        }

        let is2xx = (200..<300).contains(http.statusCode)
        if is2xx {
            if let validate2xxResponse {
                do {
                    try validate2xxResponse(http)
                } catch {
                    state.withLock { $0.terminalError = error }
                    completionHandler(.cancel)
                    return
                }
            }
            if dataTask.originalRequest?.httpMethod != "HEAD",
               http.expectedContentLength > Int64(maxBytes) {
                state.withLock { $0.terminalError = BoundedHTTPDataError.payloadTooLarge }
                completionHandler(.cancel)
                return
            }
            state.withLock { s in
                s.httpResponse = http
                s.is2xx = true
                s.activeLimit = maxBytes
                if http.expectedContentLength > 0 {
                    s.buffer.reserveCapacity(min(Int(http.expectedContentLength), min(maxBytes, 2 * 1024 * 1024)))
                }
            }
            completionHandler(.allow)
            return
        }

        // Non-2xx response
        if !truncateErrorBody {
            if dataTask.originalRequest?.httpMethod != "HEAD",
               http.expectedContentLength > Int64(errorMaxBytes) {
                state.withLock {
                    $0.httpResponse = http
                    $0.terminalError = BoundedHTTPDataError.payloadTooLarge
                }
                completionHandler(.cancel)
                return
            }
            state.withLock { s in
                s.httpResponse = http
                s.is2xx = false
                s.activeLimit = errorMaxBytes
                if http.expectedContentLength > 0 {
                    s.buffer.reserveCapacity(min(Int(http.expectedContentLength), min(errorMaxBytes, 64 * 1024)))
                }
            }
            completionHandler(.allow)
            return
        }

        if errorMaxBytes == 0 {
            state.withLock { s in
                s.httpResponse = http
                s.is2xx = false
                s.completedEarlyWithErrorBody = true
            }
            completionHandler(.cancel)
            return
        }

        state.withLock { s in
            s.httpResponse = http
            s.is2xx = false
            s.activeLimit = errorMaxBytes
            s.buffer.reserveCapacity(min(errorMaxBytes, 32_768))
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onBytesTransferred?(bytesSent, 0)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        onBytesTransferred?(0, Int64(data.count))
        let shouldCancel: Bool = state.withLock { s in
            guard !s.finished, !s.cancelledByCaller else { return true }
            if s.is2xx || !truncateErrorBody {
                guard data.count <= s.activeLimit - s.buffer.count else {
                    s.buffer.removeAll(keepingCapacity: false)
                    s.terminalError = BoundedHTTPDataError.payloadTooLarge
                    return true
                }
                s.buffer.append(data)
                return false
            } else {
                let remaining = s.activeLimit - s.buffer.count
                if remaining > 0 {
                    s.buffer.append(data.prefix(remaining))
                }
                if s.buffer.count >= s.activeLimit {
                    s.completedEarlyWithErrorBody = true
                    return true
                }
                return false
            }
        }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: (
            CheckedContinuation<(data: Data, response: HTTPURLResponse), Error>?,
            Result<(data: Data, response: HTTPURLResponse), Error>
        ) = state.withLock { s in
            s.task = nil
            guard !s.finished, let cont = s.continuation else {
                return (nil, .failure(CancellationError()))
            }
            s.finished = true
            s.continuation = nil

            if s.cancelledByCaller {
                s.buffer.removeAll(keepingCapacity: false)
                return (cont, .failure(CancellationError()))
            }
            if s.completedEarlyWithErrorBody, let http = s.httpResponse {
                let body = s.buffer
                s.buffer.removeAll(keepingCapacity: false)
                return (cont, .success((body, http)))
            }
            if let terminalError = s.terminalError {
                s.buffer.removeAll(keepingCapacity: false)
                return (cont, .failure(terminalError))
            }
            if let error {
                if !s.is2xx, truncateErrorBody, let http = s.httpResponse {
                    let body = s.buffer
                    s.buffer.removeAll(keepingCapacity: false)
                    return (cont, .success((body, http)))
                }
                s.buffer.removeAll(keepingCapacity: false)
                return (cont, .failure(error))
            }
            guard let http = s.httpResponse else {
                s.buffer.removeAll(keepingCapacity: false)
                return (cont, .failure(BoundedHTTPDataError.nonHTTPResponse))
            }
            let body = s.buffer
            s.buffer.removeAll(keepingCapacity: false)
            return (cont, .success((body, http)))
        }
        outcome.0?.resume(with: outcome.1)
    }
}
