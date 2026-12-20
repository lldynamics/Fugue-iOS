import Foundation
import OSLog
import FugueCore

public enum WebDAVSyncError: LocalizedError, Equatable {
    case invalidURL
    case insecurePublicHTTP
    case invalidRemotePath
    case missingCredentials
    case unauthorized
    case remoteNotFound
    case preconditionFailed
    case unverifiedInitialization
    case missingRemoteValidator
    case locked
    case crossHostRedirect
    case payloadTooLarge
    case notEncryptedBackup
    case httpError(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return String(localized: "WebDAV 服务器地址无效，请输入完整 URL（如 https://dav.jianguoyun.com/dav/）。")
        case .insecurePublicHTTP: return String(localized: "请使用 HTTPS 连接 WebDAV。仅本机回环地址可使用 HTTP。")
        case .invalidRemotePath: return String(localized: "云端同步文件路径无效，不能包含 .. 或特殊查询字符。")
        case .missingCredentials: return String(localized: "请完整填写 WebDAV 账号与密码。")
        case .unauthorized: return String(localized: "WebDAV 身份验证失败，请核对账号或应用专用密码。")
        case .remoteNotFound: return String(localized: "云端尚未找到该同步文件，请先上传一份加密备份。")
        case .missingRemoteValidator: return String(localized: "服务器未提供强 ETag 或可用的独占写锁。本机更改已保留。")
        case .locked: return String(localized: "其他设备正在更新云端备份，请稍后重试。")
        case .preconditionFailed: return String(localized: "云端备份在本次上传前已被其他设备更新，需要先合并云端最新版本。")
        case .unverifiedInitialization: return String(localized: "云端存在未完成的同步初始化，无法验证加密参数；本机数据未上传，请先核实远端状态。")
        case .crossHostRedirect: return String(localized: "服务器返回了跳转重定向，出于凭据安全已拦截。")
        case .payloadTooLarge: return String(localized: "备份文件超过安全体积上限，无法同步。")
        case .notEncryptedBackup: return String(localized: "云端文件不是有效的夜奔加密备份格式。")
        case .httpError(let code): return String(localized: "WebDAV 请求失败（HTTP \(code)）。")
        }
    }
}

public struct WebDAVResolvedTarget: Equatable, Sendable {
    public let serverURL: URL
    public let targetURL: URL
    public let parentDirectories: [URL]
    public init(serverURL: URL, targetURL: URL, parentDirectories: [URL]) {
        self.serverURL = serverURL; self.targetURL = targetURL; self.parentDirectories = parentDirectories
    }
}

public struct WebDAVRemoteMetadata: Equatable, Sendable {
    public let exists: Bool
    public let etag: String?
    public let lastModified: Date?
    public let contentLength: Int64?
    public var serverDate: Date? = nil
    public var wasRedirected = false

    public init(exists: Bool, etag: String?, lastModified: Date?, contentLength: Int64?, serverDate: Date? = nil, wasRedirected: Bool = false) {
        self.exists = exists; self.etag = etag; self.lastModified = lastModified; self.contentLength = contentLength; self.serverDate = serverDate; self.wasRedirected = wasRedirected
    }

    public static let missing = WebDAVRemoteMetadata(exists: false, etag: nil, lastModified: nil, contentLength: nil)

    public var exactStrongETag: String? {
        exists && !wasRedirected && WebDAVSyncService.isStrongETag(etag) ? etag : nil
    }

    public var syncMetadata: SyncObjectMetadata {
        SyncObjectMetadata(exists: exists, etag: etag, lastModified: lastModified, contentLength: contentLength)
    }
}

/// Counts HTTP body bytes reported by URLSession, including retries and partial transfers.
public final class WebDAVTransferMeter: @unchecked Sendable {
    @TaskLocal public static var current: WebDAVTransferMeter?
    private static let logger = FugueLog.sync
    private let lock = NSLock()
    private var sent: Int64 = 0
    private var received: Int64 = 0
    public init() {}

    public func record(sent: Int64 = 0, received: Int64 = 0) {
        lock.withLock {
            self.sent += sent
            self.received += received
        }
    }

    public var totals: (sent: Int64, received: Int64) { lock.withLock { (sent, received) } }

    @MainActor
    public static func measure<T>(_ operation: () async throws -> T) async rethrows -> T {
        let meter = WebDAVTransferMeter()
        defer {
            let bytes = meter.totals
            logger.info("WebDAV sync body bytes uploaded=\(bytes.sent) downloaded=\(bytes.received)")
        }
        return try await $current.withValue(meter) { try await operation() }
    }
}

public enum WebDAVSyncService {
    public static let maximumFileBytes = 256 * 1024 * 1024
    public static let webDAVPasswordAccount = "webdav/password"
    public static let webDAVPassphraseAccount = "webdav/sync-passphrase"

    private static let redirectGuard = BoundedHTTPRedirectDelegate.sameOrigin
    private static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
    }()

    public static func validatedServerURL(_ rawServerURL: String) throws -> URL {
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

    public static func resolvedTarget(serverURL rawServerURL: String, remotePath rawPath: String) throws -> WebDAVResolvedTarget {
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

    public static func basicAuthHeader(username: String, password: String) -> String {
        let credentials = "\(username):\(password)"
        let encoded = Data(credentials.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    private static func makeAuthorizedRequest(
        url: URL,
        method: String? = nil,
        username: String,
        password: String,
        noCache: Bool = false,
        timeout: TimeInterval? = nil,
        requireCredentials: Bool = true
    ) throws -> URLRequest {
        let user = requireCredentials ? username.trimmingCharacters(in: .whitespacesAndNewlines) : username
        if requireCredentials, user.isEmpty || password.isEmpty {
            throw WebDAVSyncError.missingCredentials
        }
        var request = URLRequest(
            url: url,
            cachePolicy: noCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        )
        if let method { request.httpMethod = method }
        if let timeout { request.timeoutInterval = timeout }
        if noCache {
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        }
        request.setValue(basicAuthHeader(username: user, password: password), forHTTPHeaderField: "Authorization")
        return request
    }

    public static func testConnection(
        serverURL rawServerURL: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws {
        let serverURL = try validatedServerURL(rawServerURL)
        let request = try makeAuthorizedRequest(
            url: serverURL,
            method: "OPTIONS",
            username: username,
            password: password
        )

        let (_, http) = try await boundedResponse(to: request, session: session)
        try validateStatusCode(http.statusCode, allow207: true)
    }

    public static func parseHTTPDate(_ raw: String) -> Date? {
        HTTPDateParser.parseHTTPDate(raw)
    }

    public static func isStrongETag(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        let bytes = trimmed.utf8
        return bytes.count >= 2 && bytes.first == 34 && bytes.last == 34 &&
            bytes.dropFirst().dropLast().allSatisfy { $0 == 33 || (35...126).contains($0) || $0 >= 128 }
    }

    public static func formatHTTPDate(_ date: Date) -> String {
        HTTPDateParser.formatRFC1123(date)
    }

    public static func metadata(from http: HTTPURLResponse, exists: Bool = true, requestedURL: URL? = nil) -> WebDAVRemoteMetadata {
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastMod = http.value(forHTTPHeaderField: "Last-Modified").flatMap(parseHTTPDate)
        let length = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return WebDAVRemoteMetadata(
            exists: exists,
            etag: (etag?.isEmpty == false) ? etag : nil,
            lastModified: lastMod,
            contentLength: length,
            serverDate: http.value(forHTTPHeaderField: "Date").flatMap(parseHTTPDate),
            wasRedirected: requestedURL.map { http.url != $0 } ?? false
        )
    }

    public static func fetchRemoteMetadata(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        timeout: TimeInterval? = nil,
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let head = try makeAuthorizedRequest(
            url: resolved.targetURL,
            method: "HEAD",
            username: username,
            password: password,
            noCache: true,
            timeout: timeout
        )

        let (_, http) = try await boundedResponse(to: head, session: session)
        guard http.url == resolved.targetURL else { throw CloudSyncError.unverifiedPublication }
        if http.statusCode == 404 {
            return .missing
        }
        try validateStatusCode(http.statusCode, allow207: false)
        return metadata(from: http, requestedURL: resolved.targetURL)
    }

    /// Query the immediate children only. A missing, restricted or oversized listing falls back to HEAD.
    public static func listedBlobs(serverURL: String, directoryPath: String, wanted: Set<String>? = nil, username: String,
                            password: String, session: URLSession?) async throws -> [String: WebDAVBlobListing.File] {
        let target = try resolvedTarget(serverURL: serverURL, remotePath: directoryPath).targetURL
        let directory = target.appendingPathComponent("", isDirectory: true)
        var request = try makeAuthorizedRequest(
            url: directory,
            method: "PROPFIND",
            username: username,
            password: password,
            noCache: true
        )
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<propfind xmlns="DAV:"><prop><resourcetype/><getetag/></prop></propfind>"#.utf8)
        do {
            let (data, response) = try await boundedResponse(to: request, session: session, maxBytes: 4 * 1024 * 1024, allowsRedirects: false)
            switch response.statusCode {
            case 207 where response.url == directory:
                let files = WebDAVBlobListing.files(in: data, directory: directory, wanted: wanted)
                try Task.checkCancellation()
                return files
            case 301, 302, 307, 308, 400, 403, 404, 405, 501: return [:]
            default:
                try validateStatusCode(response.statusCode, allow207: true)
                return [:]
            }
        } catch WebDAVSyncError.payloadTooLarge {
            return [:]
        }
    }

    public static func deleteRetiredRevision(
        _ revision: WebDAVRevisionRetention.Revision, serverURL: String, root: String,
        username: String, password: String, manifestETag: String, session: URLSession?
    ) async throws {
        guard let etag = revision.etag, isStrongETag(etag) else { throw WebDAVSyncError.missingRemoteValidator }
        var request = try retirementRequest(revision, serverURL: serverURL, root: root, username: username,
                                            password: password, manifestETag: manifestETag)
        request.httpMethod = "DELETE"
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        let (_, http) = try await boundedResponse(to: request, session: session, maxBytes: 16 * 1024, allowsRedirects: false)
        guard http.url == request.url else { throw WebDAVSyncError.crossHostRedirect }
        switch http.statusCode {
        case 200, 204, 404: return
        default:
            try validateStatusCode(http.statusCode, allow207: false)
            throw WebDAVSyncError.httpError(http.statusCode)
        }
    }

    public static func verifiesRetirementPrecondition(
        _ revision: WebDAVRevisionRetention.Revision, serverURL: String, root: String,
        username: String, password: String, manifestETag: String, session: URLSession?
    ) async throws -> Bool {
        // A read-only probe for the cross-resource DAV condition. A server that ignores it
        // returns normal metadata, so that server never gets a retirement DELETE.
        var request = try retirementRequest(revision, serverURL: serverURL, root: root, username: username,
                                            password: password, manifestETag: manifestETag, negateManifestCondition: true)
        request.httpMethod = "HEAD"
        let (_, http) = try await boundedResponse(to: request, session: session, maxBytes: 16 * 1024, allowsRedirects: false)
        return http.url == request.url && http.statusCode == 412
    }

    private static func retirementRequest(
        _ revision: WebDAVRevisionRetention.Revision, serverURL: String, root: String,
        username: String, password: String, manifestETag: String, negateManifestCondition: Bool = false
    ) throws -> URLRequest {
        guard isStrongETag(manifestETag), CASBlobStore.isValidDigest(revision.digest) else {
            throw WebDAVSyncError.missingRemoteValidator
        }
        let file = try resolvedTarget(serverURL: serverURL, remotePath: "\(root)/\(revision.fileName)").targetURL
        let manifest = try resolvedTarget(
            serverURL: serverURL, remotePath: "\(root)/\(FugueV2Constants.manifestEncryptedFileName)"
        ).targetURL
        var request = try makeAuthorizedRequest(
            url: file,
            username: username,
            password: password,
            noCache: true,
            timeout: 5
        )
        let prefix = negateManifestCondition ? "Not " : ""
        request.setValue("<\(manifest.absoluteString)> (\(prefix)[\(manifestETag)])", forHTTPHeaderField: "If")
        return request
    }

    public struct WriteLock: Sendable {
        public let url: URL
        public let token: String
        public init(url: URL, token: String) { self.url = url; self.token = token }
    }

    public static func acquireWriteLock(serverURL: String, remotePath: String, username: String, password: String,
                                 session: URLSession?) async throws -> WriteLock {
        let url = try resolvedTarget(serverURL: serverURL, remotePath: remotePath).targetURL
        var request = try makeAuthorizedRequest(
            url: url,
            method: "LOCK",
            username: username,
            password: password,
            requireCredentials: false
        )
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Second-120", forHTTPHeaderField: "Timeout")
        request.setValue("*", forHTTPHeaderField: "If-Match") // Never create a lock-null resource.
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<lockinfo xmlns="DAV:"><lockscope><exclusive/></lockscope><locktype><write/></locktype></lockinfo>"#.utf8)
        let (_, http) = try await boundedResponse(to: request, session: session, allowsRedirects: false)
        guard http.url == nil || http.url == url else { throw WebDAVSyncError.missingRemoteValidator }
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

    public static func releaseWriteLock(_ lock: WriteLock, username: String, password: String, session: URLSession?) async throws {
        var request = try makeAuthorizedRequest(
            url: lock.url,
            method: "UNLOCK",
            username: username,
            password: password,
            requireCredentials: false
        )
        request.setValue(lock.token, forHTTPHeaderField: "Lock-Token")
        let (_, http) = try await boundedResponse(to: request, session: session, allowsRedirects: false)
        guard http.url == nil || http.url == lock.url else { throw WebDAVSyncError.missingRemoteValidator }
        if http.statusCode == 404 || http.statusCode == 409 { return } // Already expired or removed.
        try validateStatusCode(http.statusCode, allow207: false)
    }

    @discardableResult
    public static func uploadEncryptedData(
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

    /// Reuse parent collections confirmed by a manifest read or a completed PUT in this push.
    public actor UploadDirectories {
        private var confirmed = Set<URL>()
        public init() {}
        public func unconfirmed(_ urls: [URL]) -> [URL] { urls.filter { !confirmed.contains($0) } }
        public func record(_ urls: [URL]) { confirmed.formUnion(urls) }
    }

    @discardableResult
    public static func uploadRawData(
        _ data: Data,
        contentType: String,
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        ifMatchETag: String? = nil,
        ifUnmodifiedSince: Date? = nil,
        ifNoneMatchStar: Bool = false,
        writeLock: WriteLock? = nil,
        directories: UploadDirectories? = nil,
        validateConfiguration: @MainActor @Sendable () throws -> Void = {},
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        guard data.count <= WebDAVSyncService.maximumFileBytes else {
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
            writeLock: writeLock,
            directories: directories,
            validateConfiguration: validateConfiguration,
            session: session
        )
    }

    @discardableResult
    public static func uploadRawFile(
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
        directories: UploadDirectories? = nil,
        validateConfiguration: @MainActor @Sendable () throws -> Void = {},
        session: URLSession? = nil
    ) async throws -> WebDAVRemoteMetadata {
        let resourceValues = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resourceValues.isRegularFile == true,
              let fileSize = resourceValues.fileSize else {
            throw WebDAVSyncError.httpError(0)
        }
        guard fileSize <= WebDAVSyncService.maximumFileBytes else {
            throw WebDAVSyncError.payloadTooLarge
        }
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }

        let auth = basicAuthHeader(username: cleanUser, password: password)
        let activeSession = session ?? defaultSession

        let parents = resolved.parentDirectories
        let pending = await directories?.unconfirmed(parents) ?? parents
        try await prepareCollections(pending, auth: auth, session: activeSession, validateConfiguration: validateConfiguration)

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

        // A missing parent after an earlier successful write invalidates this push's directory observations.
        // Let the next push verify the whole snapshot before publishing a new manifest.
        try await validateConfiguration()
        let (_, http) = try await boundedResponse(to: put, session: activeSession, uploadFile: fileURL, allowsRedirects: false)
        try await validateConfiguration()
        guard http.url == resolved.targetURL else { throw CloudSyncError.unverifiedPublication }
        if http.statusCode == 412 {
            throw WebDAVSyncError.preconditionFailed
        }
        try validateStatusCode(http.statusCode, allow207: false)
        guard [200, 201, 204].contains(http.statusCode) else { throw CloudSyncError.unverifiedPublication }
        await directories?.record(parents)
        return metadata(from: http, requestedURL: resolved.targetURL)
    }

    private static func prepareCollections(_ urls: [URL], auth: String, session: URLSession,
                                           validateConfiguration: @MainActor @Sendable () throws -> Void) async throws {
        for dirURL in urls {
            try Task.checkCancellation()
            try await validateConfiguration()
            var mkcol = URLRequest(url: dirURL)
            mkcol.httpMethod = "MKCOL"
            mkcol.setValue(auth, forHTTPHeaderField: "Authorization")
            let (_, http) = try await boundedResponse(to: mkcol, session: session)
            try await validateConfiguration()
            if http.statusCode == 401 || http.statusCode == 403 {
                throw WebDAVSyncError.unauthorized
            }
            if (300...399).contains(http.statusCode) {
                throw WebDAVSyncError.crossHostRedirect
            }
        }
    }

    public static func downloadRawData(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        maxBytes: Int = WebDAVSyncService.maximumFileBytes,
        session: URLSession? = nil
    ) async throws -> (Data, WebDAVRemoteMetadata) {
        let resolved = try resolvedTarget(serverURL: rawServerURL, remotePath: remotePath)
        let get = try makeAuthorizedRequest(
            url: resolved.targetURL,
            method: "GET",
            username: username,
            password: password,
            noCache: true
        )

        let (data, http) = try await boundedResponse(to: get, session: session, maxBytes: maxBytes, validateDownload: true)
        return (data, metadata(from: http, requestedURL: resolved.targetURL))
    }

    /// Limit both download and control replies; HEAD advertises the resource size, not the response size.
    fileprivate static func boundedResponse(
        to request: URLRequest, session: URLSession?, uploadFile: URL? = nil,
        maxBytes: Int = 1024 * 1024, validateDownload: Bool = false, allowsRedirects: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        let activeSession = session ?? defaultSession
        let meter = WebDAVTransferMeter.current
        let validator: (@Sendable (HTTPURLResponse) throws -> Void)?
        if validateDownload {
            validator = { (http: HTTPURLResponse) throws in
                if http.statusCode == 404 { throw WebDAVSyncError.remoteNotFound }
                try WebDAVSyncService.validateStatusCode(http.statusCode, allow207: false)
            }
        } else {
            validator = nil
        }
        do {
            return try await BoundedHTTPDataReader.data(
                for: request,
                session: activeSession,
                maxBytes: maxBytes,
                errorMaxBytes: maxBytes,
                truncateErrorBody: false,
                redirectPolicy: allowsRedirects ? .sameOrigin : .disallow,
                uploadFile: uploadFile,
                validateResponse: validator,
                onBytesTransferred: { sent, received in
                    meter?.record(sent: sent, received: received)
                }
            )
        } catch BoundedHTTPDataError.payloadTooLarge {
            throw WebDAVSyncError.payloadTooLarge
        } catch BoundedHTTPDataError.nonHTTPResponse {
            throw WebDAVSyncError.httpError(0)
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        }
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

    fileprivate static func buildAuthorizedRequest(
        url: URL, method: String, username: String, password: String, noCache: Bool = false
    ) throws -> URLRequest {
        try makeAuthorizedRequest(url: url, method: method, username: username, password: password, noCache: noCache)
    }
}

/// Scoped WebDAV object transport conforming to `SyncObjectTransport` while preserving rich
/// `WebDAVRemoteMetadata`, `WriteLock`, redirect-check, and directory-cache semantics for WebDAV sync.
public struct WebDAVObjectTransport: SyncObjectTransport {
    public let serverURL: String
    public let root: String
    public let username: String
    public let password: String
    public var session: URLSession? = nil
    public var directories: WebDAVSyncService.UploadDirectories? = nil
    public var validateRequest: @MainActor @Sendable () throws -> Void = {}

    public init(
        serverURL: String,
        root: String,
        username: String,
        password: String,
        session: URLSession? = nil,
        directories: WebDAVSyncService.UploadDirectories? = nil,
        validateRequest: @escaping @MainActor @Sendable () throws -> Void = {}
    ) {
        self.serverURL = serverURL
        self.root = root
        self.username = username
        self.password = password
        self.session = session
        self.directories = directories
        self.validateRequest = validateRequest
    }

    public func fullPath(for relativePath: String) -> String {
        let trimmedRoot = root.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedRelative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedRoot.isEmpty ? trimmedRelative : "\(trimmedRoot)/\(trimmedRelative)"
    }

    public func fetchMetadata(relativePath: String, timeout: TimeInterval? = nil) async throws -> WebDAVRemoteMetadata {
        try await validateRequest()
        let value = try await WebDAVSyncService.fetchRemoteMetadata(
            serverURL: serverURL, remotePath: fullPath(for: relativePath),
            username: username, password: password, timeout: timeout, session: session
        )
        try await validateRequest()
        return value
    }

    public func download(relativePath: String, maxBytes: Int = WebDAVSyncService.maximumFileBytes) async throws -> (Data, WebDAVRemoteMetadata) {
        try await validateRequest()
        let value = try await WebDAVSyncService.downloadRawData(
            serverURL: serverURL, remotePath: fullPath(for: relativePath),
            username: username, password: password, maxBytes: maxBytes, session: session
        )
        try await validateRequest()
        return value
    }

    @discardableResult
    public func upload(
        _ data: Data, contentType: String, relativePath: String,
        ifMatchETag: String? = nil, ifUnmodifiedSince: Date? = nil, ifNoneMatchStar: Bool = false,
        writeLock: WebDAVSyncService.WriteLock? = nil,
        validateConfiguration: @MainActor @Sendable () throws -> Void = {}
    ) async throws -> WebDAVRemoteMetadata {
        try await validateRequest()
        let value = try await WebDAVSyncService.uploadRawData(
            data, contentType: contentType, serverURL: serverURL, remotePath: fullPath(for: relativePath),
            username: username, password: password, ifMatchETag: ifMatchETag, ifUnmodifiedSince: ifUnmodifiedSince,
            ifNoneMatchStar: ifNoneMatchStar, writeLock: writeLock, directories: directories,
            validateConfiguration: { try validateRequest(); try validateConfiguration() }, session: session
        )
        try await validateRequest()
        return value
    }

    public func listedBlobs(directory: String, wanted: Set<String>? = nil) async throws -> [String: WebDAVBlobListing.File] {
        try await validateRequest()
        let value = try await WebDAVSyncService.listedBlobs(
            serverURL: serverURL, directoryPath: fullPath(for: directory), wanted: wanted,
            username: username, password: password, session: session
        )
        try await validateRequest()
        return value
    }

    public func deleteRetiredRevision(_ revision: WebDAVRevisionRetention.Revision, manifestETag: String) async throws {
        try await validateRequest()
        try await WebDAVSyncService.deleteRetiredRevision(
            revision, serverURL: serverURL, root: root, username: username, password: password,
            manifestETag: manifestETag, session: session
        )
        try await validateRequest()
    }

    public func verifiesRetirementPrecondition(_ revision: WebDAVRevisionRetention.Revision, manifestETag: String) async throws -> Bool {
        try await validateRequest()
        let value = try await WebDAVSyncService.verifiesRetirementPrecondition(
            revision, serverURL: serverURL, root: root, username: username, password: password,
            manifestETag: manifestETag, session: session
        )
        try await validateRequest()
        return value
    }

    // MARK: - SyncObjectTransport

    public func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        try await fetchMetadata(relativePath: relativePath).syncMetadata
    }

    public func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        let (data, meta) = try await download(relativePath: relativePath, maxBytes: maxBytes)
        return (data, meta.syncMetadata)
    }

    public func putObject(
        relativePath: String, data: Data, contentType: String, ifMatch: String?, ifNoneMatch: String?
    ) async throws -> SyncObjectMetadata {
        try await upload(
            data, contentType: contentType, relativePath: relativePath,
            ifMatchETag: ifMatch, ifNoneMatchStar: ifNoneMatch == "*"
        ).syncMetadata
    }

    public func listObjects(prefix: String, maxKeys: Int) async throws -> [String] {
        guard maxKeys > 0 else { return [] }
        let trimmedPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let files = try await listedBlobs(directory: trimmedPrefix, wanted: nil)
        let dirPrefix = trimmedPrefix.isEmpty ? "" : "\(trimmedPrefix)/"
        return files.keys.sorted().prefix(maxKeys).map { "\(dirPrefix)\($0)" }
    }

    public func deleteObject(relativePath: String, ifMatch: String?) async throws {
        try await validateRequest()
        let resolved = try WebDAVSyncService.resolvedTarget(serverURL: serverURL, remotePath: fullPath(for: relativePath))
        var request = try WebDAVSyncService.buildAuthorizedRequest(
            url: resolved.targetURL, method: "DELETE", username: username, password: password, noCache: true
        )
        if let ifMatch, !ifMatch.isEmpty {
            request.setValue(ifMatch, forHTTPHeaderField: "If-Match")
        }
        let (_, http) = try await WebDAVSyncService.boundedResponse(to: request, session: session, maxBytes: 16 * 1024, allowsRedirects: false)
        try await validateRequest()
        guard http.url == request.url else { throw WebDAVSyncError.crossHostRedirect }
        if http.statusCode == 412 { throw WebDAVSyncError.preconditionFailed }
        if http.statusCode == 404 || (200...299).contains(http.statusCode) { return }
        try WebDAVSyncService.validateStatusCode(http.statusCode, allow207: false)
    }
}
