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
                  source.host?.lowercased() == next.host?.lowercased(),
                  Self.effectivePort(of: source) == Self.effectivePort(of: next) else {
                return false
            }
            return true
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

/// Chunked, memory-bounded HTTP response reader backed by `URLSessionDataDelegate`.
///
/// Replaces per-byte `URLSession.AsyncBytes` iteration loops so multi-megabyte responses
/// (S3 blobs/archives, TTS audio, embeddings, web pages, model catalogs) accumulate in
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
        validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        try Task.checkCancellation()
        let delegate = BoundedDataDelegate(
            maxBytes: max(0, maxBytes),
            errorMaxBytes: max(0, errorMaxBytes),
            truncateErrorBody: truncateErrorBody,
            redirectPolicy: redirectPolicy,
            validate2xxResponse: validate2xxResponse
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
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
    private let validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    private let state = Mutex(State())

    init(
        maxBytes: Int,
        errorMaxBytes: Int,
        truncateErrorBody: Bool,
        redirectPolicy: BoundedHTTPRedirectPolicy,
        validate2xxResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    ) {
        self.maxBytes = maxBytes
        self.errorMaxBytes = errorMaxBytes
        self.truncateErrorBody = truncateErrorBody
        self.redirectPolicy = redirectPolicy
        self.validate2xxResponse = validate2xxResponse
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
            if http.expectedContentLength > Int64(errorMaxBytes) {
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

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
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
