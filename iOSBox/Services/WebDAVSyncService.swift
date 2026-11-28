import Foundation

enum WebDAVSyncError: LocalizedError, Equatable {
    case invalidURL
    case insecurePublicHTTP
    case invalidRemotePath
    case missingCredentials
    case unauthorized
    case remoteNotFound
    case preconditionFailed
    case missingRemoteValidator
    case locked
    case crossHostRedirect
    case payloadTooLarge
    case notEncryptedBackup
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "WebDAV 服务器地址无效，请输入完整 URL（如 https://dav.jianguoyun.com/dav/）。")
        case .insecurePublicHTTP:
            return String(localized: "请使用 HTTPS 连接 WebDAV。仅本机回环地址可使用 HTTP。")
        case .invalidRemotePath:
            return String(localized: "云端同步文件路径无效，不能包含 .. 或特殊查询字符。")
        case .missingCredentials:
            return String(localized: "请完整填写 WebDAV 账号与密码。")
        case .unauthorized:
            return String(localized: "WebDAV 身份验证失败，请核对账号或应用专用密码。")
        case .remoteNotFound:
            return String(localized: "云端尚未找到该同步文件，请先上传一份加密备份。")
        case .missingRemoteValidator:
            return String(localized: "服务器未提供强 ETag 或可用的独占写锁。本机更改已保留。")
        case .locked:
            return String(localized: "其他设备正在更新云端备份，请稍后重试。")
        case .preconditionFailed:
            return String(localized: "云端备份在本次上传前已被其他设备更新，需要先合并云端最新版本。")
        case .crossHostRedirect:
            return String(localized: "服务器返回了跳转重定向，出于凭据安全已拦截。")
        case .payloadTooLarge:
            return String(localized: "备份文件超过安全体积上限，无法同步。")
        case .notEncryptedBackup:
            return String(localized: "云端文件不是有效的夜奔加密备份格式。")
        case .httpError(let code):
            return String(localized: "WebDAV 请求失败（HTTP \(code)）。")
        }
    }
}

struct WebDAVResolvedTarget: Equatable {
    let serverURL: URL
    let targetURL: URL
    let parentDirectories: [URL]
}

struct WebDAVRemoteMetadata: Equatable, Sendable {
    let exists: Bool
    let etag: String?
    let lastModified: Date?
    let contentLength: Int64?

    static let missing = WebDAVRemoteMetadata(exists: false, etag: nil, lastModified: nil, contentLength: nil)
}

private final class WebDAVRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static func isSameOriginRedirect(from source: URL?, to next: URL?) -> Bool {
        guard let source,
              let next,
              source.scheme?.lowercased() == next.scheme?.lowercased(),
              source.host?.lowercased() == next.host?.lowercased(),
              effectivePort(of: source) == effectivePort(of: next) else {
            return false
        }
        return true
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if Self.isSameOriginRedirect(from: response.url, to: request.url) {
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

private final class WebDAVBoundedDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let validateDownload: Bool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var httpResponse: HTTPURLResponse?
    private var data = Data()
    private var terminalError: Error?

    init(maxBytes: Int, validateDownload: Bool = true, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        self.validateDownload = validateDownload
        self.maxBytes = maxBytes
        self.continuation = continuation
    }

    func failWithCancellationIfPending() {
        let pending = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard let cont = continuation else { return nil }
            continuation = nil
            data.removeAll(keepingCapacity: false)
            return cont
        }
        pending?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if WebDAVRedirectGuardDelegate.isSameOriginRedirect(from: response.url, to: request.url) {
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
            lock.withLock { terminalError = WebDAVSyncError.httpError(0) }
            completionHandler(.cancel)
            return
        }
        if validateDownload && http.statusCode == 404 {
            lock.withLock { terminalError = WebDAVSyncError.remoteNotFound }
            completionHandler(.cancel)
            return
        }
        do {
            if validateDownload { try WebDAVSyncService.validateStatusCode(http.statusCode, allow207: false) }
        } catch {
            lock.withLock { terminalError = error }
            completionHandler(.cancel)
            return
        }
        if dataTask.originalRequest?.httpMethod != "HEAD", http.expectedContentLength > Int64(maxBytes) {
            lock.withLock { terminalError = WebDAVSyncError.payloadTooLarge }
            completionHandler(.cancel)
            return
        }
        lock.withLock {
            httpResponse = http
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(http.expectedContentLength), 2 * 1024 * 1024))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let exceeded = lock.withLock { () -> Bool in
            guard terminalError == nil else { return true }
            if chunk.count > maxBytes - data.count {
                terminalError = WebDAVSyncError.payloadTooLarge
                data.removeAll(keepingCapacity: false)
                return true
            }
            data.append(chunk)
            return false
        }
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: (CheckedContinuation<(Data, HTTPURLResponse), Error>?, Result<(Data, HTTPURLResponse), Error>) = lock.withLock {
            guard let cont = continuation else { return (nil, .failure(CancellationError())) }
            continuation = nil
            if let terminalError {
                return (cont, .failure(terminalError))
            }
            if let error {
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    return (cont, .failure(CancellationError()))
                }
                return (cont, .failure(error))
            }
            guard let httpResponse else {
                return (cont, .failure(WebDAVSyncError.httpError(0)))
            }
            let payload = data
            data.removeAll(keepingCapacity: false)
            return (cont, .success((payload, httpResponse)))
        }
        guard let cont = outcome.0 else { return }
        switch outcome.1 {
        case .success(let value): cont.resume(returning: value)
        case .failure(let err): cont.resume(throwing: err)
        }
    }
}

private final class WebDAVCancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var delegate: WebDAVBoundedDownloadDelegate?
    private var cancelled = false

    func bind(task: URLSessionDataTask, delegate: WebDAVBoundedDownloadDelegate) -> Bool {
        lock.withLock {
            self.task = task
            self.delegate = delegate
            return cancelled
        }
    }

    func cancel() {
        let pair = lock.withLock { () -> (URLSessionDataTask?, WebDAVBoundedDownloadDelegate?) in
            cancelled = true
            return (task, delegate)
        }
        pair.0?.cancel()
        pair.1?.failWithCancellationIfPending()
    }
}

enum WebDAVSyncService {
    static let webDAVPasswordAccount = "webdav/password"
    static let webDAVPassphraseAccount = "webdav/sync-passphrase"

    private static let redirectGuard = WebDAVRedirectGuardDelegate()
    private static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
    }()

    static func validatedServerURL(_ rawServerURL: String) throws -> URL {
        let trimmed = rawServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw WebDAVSyncError.invalidURL
        }
        if NetworkLocation.isInsecureServiceURL(trimmed) {
            throw WebDAVSyncError.insecurePublicHTTP
        }
        let normalizedString = trimmed.hasSuffix("/") ? trimmed : "\(trimmed)/"
        guard let url = URL(string: normalizedString) else {
            throw WebDAVSyncError.invalidURL
        }
        return url
    }

    static func resolvedTarget(serverURL rawServerURL: String, remotePath rawPath: String) throws -> WebDAVResolvedTarget {
        let serverURL = try validatedServerURL(rawServerURL)
        let cleanPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty,
              !cleanPath.contains("?"),
              !cleanPath.contains("#"),
              !cleanPath.contains("\\") else {
            throw WebDAVSyncError.invalidRemotePath
        }

        let segments = cleanPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !segments.isEmpty else {
            throw WebDAVSyncError.invalidRemotePath
        }
        for segment in segments {
            if segment == "." || segment == ".." || segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw WebDAVSyncError.invalidRemotePath
            }
        }

        var parentDirs: [URL] = []
        var cursor = serverURL
        for idx in 0..<(segments.count - 1) {
            cursor = cursor.appendingPathComponent(segments[idx], isDirectory: true)
            parentDirs.append(cursor)
        }
        let targetURL = cursor.appendingPathComponent(segments[segments.count - 1], isDirectory: false)
        return WebDAVResolvedTarget(serverURL: serverURL, targetURL: targetURL, parentDirectories: parentDirs)
    }

    static func basicAuthHeader(username: String, password: String) -> String {
        let credentials = "\(username):\(password)"
        let encoded = Data(credentials.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    static func testConnection(
        serverURL rawServerURL: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws {
        let serverURL = try validatedServerURL(rawServerURL)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }

        var request = URLRequest(url: serverURL)
        request.httpMethod = "OPTIONS"
        request.setValue(basicAuthHeader(username: cleanUser, password: password), forHTTPHeaderField: "Authorization")

        let (_, http) = try await boundedResponse(to: request, session: session)
        try validateStatusCode(http.statusCode, allow207: true)
    }

    static func parseHTTPDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
            "EEE MMM  d HH:mm:ss yyyy"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    static func isStrongETag(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        let bytes = trimmed.utf8
        return bytes.count >= 2 && bytes.first == 34 && bytes.last == 34 &&
            bytes.dropFirst().dropLast().allSatisfy { $0 == 33 || (35...126).contains($0) || $0 >= 128 }
    }

    static func formatHTTPDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    static func metadata(from http: HTTPURLResponse, exists: Bool = true) -> WebDAVRemoteMetadata {
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastMod = http.value(forHTTPHeaderField: "Last-Modified").flatMap(parseHTTPDate)
        let length = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return WebDAVRemoteMetadata(
            exists: exists,
            etag: (etag?.isEmpty == false) ? etag : nil,
            lastModified: lastMod,
            contentLength: length
        )
    }

    static func fetchRemoteMetadata(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }

        var head = URLRequest(url: resolved.targetURL, cachePolicy: .reloadIgnoringLocalCacheData)
        head.httpMethod = "HEAD"
        head.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        head.setValue(basicAuthHeader(username: cleanUser, password: password), forHTTPHeaderField: "Authorization")

        let (_, http) = try await boundedResponse(to: head, session: session)
        if http.statusCode == 404 {
            return .missing
        }
        try validateStatusCode(http.statusCode, allow207: false)
        return metadata(from: http, exists: true)
    }

    struct WriteLock: Sendable {
        let url: URL
        let token: String
    }

    static func acquireWriteLock(serverURL: String, remotePath: String, username: String, password: String,
                                 session: URLSession?) async throws -> WriteLock {
        let url = try resolvedTarget(serverURL: serverURL, remotePath: remotePath).targetURL
        var request = URLRequest(url: url)
        request.httpMethod = "LOCK"
        request.setValue(basicAuthHeader(username: username, password: password), forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Second-120", forHTTPHeaderField: "Timeout")
        request.setValue("*", forHTTPHeaderField: "If-Match") // Never create a lock-null resource.
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<lockinfo xmlns="DAV:"><lockscope><exclusive/></lockscope><locktype><write/></locktype></lockinfo>"#.utf8)
        let (_, http) = try await boundedResponse(to: request, session: session)
        switch http.statusCode {
        case 200: break
        case 404, 412: throw WebDAVSyncError.preconditionFailed
        case 423: throw WebDAVSyncError.locked
        case 405, 501: throw WebDAVSyncError.missingRemoteValidator
        default:
            try validateStatusCode(http.statusCode, allow207: false)
            throw WebDAVSyncError.missingRemoteValidator
        }
        guard let token = http.value(forHTTPHeaderField: "Lock-Token")?.trimmingCharacters(in: .whitespaces),
              token.first == "<", token.last == ">" else { throw WebDAVSyncError.missingRemoteValidator }
        let uri = token.dropFirst().dropLast()
        guard uri.utf8.allSatisfy({ (33...126).contains($0) && $0 != 60 && $0 != 62 }),
              URLComponents(string: String(uri))?.scheme != nil else { throw WebDAVSyncError.missingRemoteValidator }
        return WriteLock(url: url, token: token)
    }

    static func releaseWriteLock(_ lock: WriteLock, username: String, password: String, session: URLSession?) async throws {
        var request = URLRequest(url: lock.url)
        request.httpMethod = "UNLOCK"
        request.setValue(basicAuthHeader(username: username, password: password), forHTTPHeaderField: "Authorization")
        request.setValue(lock.token, forHTTPHeaderField: "Lock-Token")
        let (_, http) = try await boundedResponse(to: request, session: session)
        if http.statusCode == 404 || http.statusCode == 409 { return } // Already expired or removed.
        try validateStatusCode(http.statusCode, allow207: false)
    }

    @discardableResult
    static func uploadEncryptedData(
        _ data: Data,
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        ifMatchETag: String? = nil,
        ifUnmodifiedSince: Date? = nil,
        ifNoneMatchStar: Bool = false,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        try await uploadRawData(
            data,
            contentType: "application/json; charset=utf-8",
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            ifMatchETag: ifMatchETag,
            ifUnmodifiedSince: ifUnmodifiedSince,
            ifNoneMatchStar: ifNoneMatchStar,
            session: session
        )
    }

    @discardableResult
    static func uploadEncryptedFile(
        _ fileURL: URL,
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        ifMatchETag: String? = nil,
        ifUnmodifiedSince: Date? = nil,
        ifNoneMatchStar: Bool = false,
        writeLock: WriteLock? = nil,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        try await uploadRawFile(
            fileURL,
            contentType: "application/json; charset=utf-8",
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            ifMatchETag: ifMatchETag,
            ifUnmodifiedSince: ifUnmodifiedSince,
            ifNoneMatchStar: ifNoneMatchStar,
            writeLock: writeLock,
            session: session
        )
    }

    @discardableResult
    static func uploadRawData(
        _ data: Data,
        contentType: String,
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        ifMatchETag: String? = nil,
        ifUnmodifiedSince: Date? = nil,
        ifNoneMatchStar: Bool = false,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        guard data.count <= BackupService.maximumFileBytes else {
            throw WebDAVSyncError.payloadTooLarge
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-upload-\(UUID().uuidString).tmp")
        try data.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: tempURL) }

        return try await uploadRawFile(
            tempURL,
            contentType: contentType,
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            ifMatchETag: ifMatchETag,
            ifUnmodifiedSince: ifUnmodifiedSince,
            ifNoneMatchStar: ifNoneMatchStar,
            session: session
        )
    }

    @discardableResult
    static func uploadRawFile(
        _ fileURL: URL,
        contentType: String,
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        ifMatchETag: String? = nil,
        ifUnmodifiedSince: Date? = nil,
        ifNoneMatchStar: Bool = false,
        writeLock: WriteLock? = nil,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        let resourceValues = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resourceValues.isRegularFile == true,
              let fileSize = resourceValues.fileSize else {
            throw WebDAVSyncError.httpError(0)
        }
        guard fileSize <= BackupService.maximumFileBytes else {
            throw WebDAVSyncError.payloadTooLarge
        }
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }

        let auth = basicAuthHeader(username: cleanUser, password: password)
        let activeSession = session ?? defaultSession

        for dirURL in resolved.parentDirectories {
            var mkcol = URLRequest(url: dirURL)
            mkcol.httpMethod = "MKCOL"
            mkcol.setValue(auth, forHTTPHeaderField: "Authorization")
            let (_, http) = try await boundedResponse(to: mkcol, session: activeSession)
            if http.statusCode == 401 || http.statusCode == 403 {
                throw WebDAVSyncError.unauthorized
            }
            if (300...399).contains(http.statusCode) {
                throw WebDAVSyncError.crossHostRedirect
            }
        }

        var put = URLRequest(url: resolved.targetURL)
        put.httpMethod = "PUT"
        put.setValue(auth, forHTTPHeaderField: "Authorization")
        put.setValue(contentType, forHTTPHeaderField: "Content-Type")
        put.setValue(String(fileSize), forHTTPHeaderField: "Content-Length")
        if let writeLock {
            guard writeLock.url == resolved.targetURL else { throw WebDAVSyncError.preconditionFailed }
            put.setValue("(\(writeLock.token))", forHTTPHeaderField: "If")
        }
        if let etag = ifMatchETag?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isStrongETag(etag) {
            put.setValue(etag, forHTTPHeaderField: "If-Match")
        } else if ifNoneMatchStar {
            put.setValue("*", forHTTPHeaderField: "If-None-Match")
        } else if let mod = ifUnmodifiedSince {
            put.setValue(formatHTTPDate(mod), forHTTPHeaderField: "If-Unmodified-Since")
        }

        let (_, http) = try await boundedResponse(to: put, session: activeSession, uploadFile: fileURL)
        if http.statusCode == 412 {
            throw WebDAVSyncError.preconditionFailed
        }
        try validateStatusCode(http.statusCode, allow207: false)
        return metadata(from: http, exists: true)
    }

    static func downloadRawData(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        maxBytes: Int = BackupService.maximumFileBytes,
        session: URLSession? = nil
    ) async throws -> (Data, WebDAVRemoteMetadata) {
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }

        var get = URLRequest(url: resolved.targetURL, cachePolicy: .reloadIgnoringLocalCacheData)
        get.httpMethod = "GET"
        get.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        get.setValue(basicAuthHeader(username: cleanUser, password: password), forHTTPHeaderField: "Authorization")

        let (data, http) = try await boundedResponse(to: get, session: session, maxBytes: maxBytes, validateDownload: true)
        return (data, metadata(from: http, exists: true))
    }

    /// Limit both download and control replies; HEAD advertises the resource size, not the response size.
    private static func boundedResponse(
        to request: URLRequest, session: URLSession?, uploadFile: URL? = nil,
        maxBytes: Int = 1024 * 1024, validateDownload: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let activeSession = session ?? defaultSession
        let taskBox = WebDAVCancellableTaskBox()
        let (data, http): (Data, HTTPURLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = WebDAVBoundedDownloadDelegate(
                    maxBytes: maxBytes, validateDownload: validateDownload,
                    continuation: continuation
                )
                let task: URLSessionDataTask
                if let uploadFile {
                    task = activeSession.uploadTask(with: request, fromFile: uploadFile)
                } else {
                    task = activeSession.dataTask(with: request)
                }
                task.delegate = delegate
                if taskBox.bind(task: task, delegate: delegate) {
                    task.cancel()
                    delegate.failWithCancellationIfPending()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            taskBox.cancel()
        }
        return (data, http)
    }

    static func downloadEncryptedBackup(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws -> (Data, WebDAVRemoteMetadata) {
        let (data, meta) = try await downloadRawData(
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            session: session
        )
        guard EncryptedBackupService.isEncryptedBackup(data) else {
            throw WebDAVSyncError.notEncryptedBackup
        }
        return (data, meta)
    }

    static func downloadEncryptedData(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws -> Data {
        try await downloadEncryptedBackup(
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            session: session
        ).0
    }

    fileprivate static func validateStatusCode(_ code: Int, allow207: Bool) throws {
        if code == 401 || code == 403 {
            throw WebDAVSyncError.unauthorized
        }
        if (300...399).contains(code) {
            throw WebDAVSyncError.crossHostRedirect
        }
        if (200...299).contains(code) || (allow207 && code == 207) {
            return
        }
        throw WebDAVSyncError.httpError(code)
    }
}
