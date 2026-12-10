import CryptoKit
import Foundation
import FugueCore

public struct S3ListObjectsPage: Equatable, Sendable {
    public let keys: [String]
    public let isTruncated: Bool
    public let nextContinuationToken: String?

    public init(keys: [String], isTruncated: Bool, nextContinuationToken: String?) {
        self.keys = keys
        self.isTruncated = isTruncated
        self.nextContinuationToken = nextContinuationToken
    }
}

public struct SyncObjectMetadata: Equatable, Sendable {
    public let exists: Bool
    public let etag: String?
    public let lastModified: Date?
    public let contentLength: Int64?

    public static let missing = SyncObjectMetadata(exists: false, etag: nil, lastModified: nil, contentLength: nil)

    public init(exists: Bool, etag: String?, lastModified: Date?, contentLength: Int64?) {
        self.exists = exists
        self.etag = etag
        self.lastModified = lastModified
        self.contentLength = contentLength
    }
}

public protocol SyncObjectTransport: Sendable {
    func headObject(relativePath: String) async throws -> SyncObjectMetadata
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata)
    func putObject(
        relativePath: String,
        data: Data,
        contentType: String,
        ifMatch: String?,
        ifNoneMatch: String?
    ) async throws -> SyncObjectMetadata
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String]
    func deleteObject(relativePath: String, ifMatch: String?) async throws
}

public enum S3SyncError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case insecurePublicHTTP
    case invalidBucket
    case invalidPrefix
    case missingCredentials
    case unauthorized
    case notFound
    case preconditionFailed
    case unverifiedInitialization
    case payloadTooLarge
    case crossOriginRedirect
    case httpError(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return String(localized: "对象存储 Endpoint 地址无效，请输入完整 URL。")
        case .insecurePublicHTTP:
            return String(localized: "对象存储必须使用 HTTPS；仅本机回环地址可使用 HTTP。")
        case .invalidBucket:
            return String(localized: "Bucket 名称无效（需 3–63 位小写字母、数字、点或短横线）。")
        case .invalidPrefix:
            return String(localized: "同步前缀路径无效，不能包含 .. 或非法字符。")
        case .missingCredentials:
            return String(localized: "请完整填写 Access Key ID、Secret Access Key 与同步加密密码。")
        case .unauthorized:
            return String(localized: "S3 签名认证失败（401/403），请核对 Access Key、Secret Key 与 Region。")
        case .notFound:
            return String(localized: "云端桶中尚未找到同步对象。")
        case .preconditionFailed:
            return String(localized: "云端快照已被其他设备更新，请先拉取合并后再上传。")
        case .unverifiedInitialization:
            return String(localized: "云端存在未完成的同步初始化，无法验证加密参数；本机数据未上传，请先核实远端状态。")
        case .payloadTooLarge:
            return String(localized: "对象体积超过安全限制。")
        case .crossOriginRedirect:
            return String(localized: "对象存储返回了跨源重定向，已拦截以保护凭据。")
        case .httpError(let code):
            return String(localized: "对象存储请求失败（HTTP \(code)）。")
        case .invalidResponse:
            return String(localized: "无法解析对象存储返回的数据。")
        }
    }
}

public struct S3SyncConfig: Codable, Equatable, Sendable {
    public var endpointURL: String
    public var region: String
    public var bucket: String
    public var prefix: String
    public var usePathStyle: Bool

    public init(
        endpointURL: String = "",
        region: String = "auto",
        bucket: String = "",
        prefix: String = "Fugue/v2",
        usePathStyle: Bool = true
    ) {
        self.endpointURL = endpointURL
        self.region = region
        self.bucket = bucket
        self.prefix = prefix
        self.usePathStyle = usePathStyle
    }

    public var normalizedPrefix: String {
        let trimmed = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n\r"))
        return trimmed.isEmpty ? "Fugue/v2" : trimmed
    }

    public var normalizedRegion: String {
        let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "auto" : trimmed
    }

    public func validatedEndpointURL() throws -> URL {
        let raw = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.fragment == nil || components.fragment == "",
              let url = components.url else {
            throw S3SyncError.invalidEndpoint
        }
        if scheme == "https" {
            // Allowed everywhere.
        } else if scheme == "http" {
            guard !NetworkLocation.isInsecureServiceURL(raw) else {
                throw S3SyncError.insecurePublicHTTP
            }
        } else {
            throw S3SyncError.invalidEndpoint
        }

        let cleanBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...63).contains(cleanBucket.count),
              cleanBucket.first?.isASCII == true,
              let first = cleanBucket.first, first.isLowercase || first.isNumber,
              let last = cleanBucket.last, last.isLowercase || last.isNumber,
              cleanBucket.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-" || $0 == ".") }),
              !cleanBucket.contains("..") else {
            throw S3SyncError.invalidBucket
        }

        let cleanPrefix = normalizedPrefix
        guard !cleanPrefix.contains(".."),
              !cleanPrefix.contains("\\"),
              !cleanPrefix.contains("?"),
              !cleanPrefix.contains("#") else {
            throw S3SyncError.invalidPrefix
        }
        return url
    }

    public func objectKey(for relativePath: String) throws -> String {
        let cleanRel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanRel.isEmpty, !cleanRel.contains(".."), !cleanRel.contains("\\") else {
            throw S3SyncError.invalidPrefix
        }
        return normalizedPrefix + "/" + cleanRel
    }
}

// MARK: - Pure CryptoKit AWS Signature Version 4

public enum AWSV4Signer {
    private static let unreservedBytes: Set<UInt8> = {
        var set = Set<UInt8>()
        for b in UInt8(ascii: "A")...UInt8(ascii: "Z") { set.insert(b) }
        for b in UInt8(ascii: "a")...UInt8(ascii: "z") { set.insert(b) }
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { set.insert(b) }
        for ch in ["-", "_", ".", "~"] { set.insert(UInt8(ch.utf8.first!)) }
        return set
    }()

    public static func uriEncode(_ input: String, encodeSlash: Bool) -> String {
        var out = ""
        out.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            if unreservedBytes.contains(byte) || (!encodeSlash && byte == UInt8(ascii: "/")) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).lowercaseHexString()
    }

    public static func hmacSHA256(key: Data, message: String) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return Data(mac)
    }

    public static func signingKey(secretKey: String, dateStamp: String, region: String, service: String = "s3") -> Data {
        let kDate = hmacSHA256(key: Data(("AWS4" + secretKey).utf8), message: dateStamp)
        let kRegion = hmacSHA256(key: kDate, message: region)
        let kService = hmacSHA256(key: kRegion, message: service)
        return hmacSHA256(key: kService, message: "aws4_request")
    }

    public static func formattedTimestamps(for date: Date) -> (amzDate: String, dateStamp: String) {
        let cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents(in: utc, from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let H = comps.hour ?? 0
        let M = comps.minute ?? 0
        let S = comps.second ?? 0
        let dateStamp = String(format: "%04d%02d%02d", y, m, d)
        let amzDate = String(format: "%04d%02d%02dT%02d%02d%02dZ", y, m, d, H, M, S)
        return (amzDate, dateStamp)
    }

    public static func sign(
        request: inout URLRequest,
        payload: Data,
        accessKeyID: String,
        secretAccessKey: String,
        region: String,
        service: String = "s3",
        date: Date = Date()
    ) throws {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host else {
            throw S3SyncError.invalidEndpoint
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let payloadHash = sha256Hex(payload)
        let (amzDate, dateStamp) = formattedTimestamps(for: date)

        let hostHeader: String
        if let port = components.port,
           !((components.scheme?.lowercased() == "https" && port == 443) || (components.scheme?.lowercased() == "http" && port == 80)) {
            hostHeader = "\(host):\(port)"
        } else {
            hostHeader = host
        }

        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let rawPath = components.path.isEmpty ? "/" : components.path
        let canonicalURI = uriEncode(rawPath, encodeSlash: false)

        let canonicalQuery: String = {
            guard let items = components.queryItems, !items.isEmpty else { return "" }
            var pairs: [(String, String)] = []
            pairs.reserveCapacity(items.count)
            for item in items {
                pairs.append((uriEncode(item.name, encodeSlash: true), uriEncode(item.value ?? "", encodeSlash: true)))
            }
            pairs.sort { lhs, rhs in
                lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }
            return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        }()

        var headerMap: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] {
            let lower = k.lowercased()
            let collapsed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .joined(separator: " ")
            headerMap[lower] = collapsed
        }
        let sortedHeaderKeys = headerMap.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys.map { "\($0):\(headerMap[$0]!)\n" }.joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let key = signingKey(secretKey: secretAccessKey, dateStamp: dateStamp, region: region, service: service)
        let signature = hmacSHA256(key: key, message: stringToSign).lowercaseHexString()
        let auth = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
    }
}

// MARK: - S3 / R2 / B2 HTTP Transport

public final class S3SyncTransport: SyncObjectTransport, Sendable {
    public let config: S3SyncConfig
    private let accessKeyID: String
    private let secretAccessKey: String
    private let session: URLSession
    private let validateBeforeRequest: (@MainActor @Sendable () throws -> Void)?

    public init(
        config: S3SyncConfig,
        accessKeyID: String,
        secretAccessKey: String,
        session: URLSession? = nil,
        validateBeforeRequest: (@MainActor @Sendable () throws -> Void)? = nil
    ) throws {
        _ = try config.validatedEndpointURL()
        let cleanAK = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSK = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAK.isEmpty, !cleanSK.isEmpty else {
            throw S3SyncError.missingCredentials
        }
        self.config = config
        self.accessKeyID = cleanAK
        self.secretAccessKey = cleanSK
        self.validateBeforeRequest = validateBeforeRequest
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpCookieStorage = nil
            cfg.httpShouldSetCookies = false
            cfg.urlCredentialStorage = nil
            cfg.urlCache = nil
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 180
            self.session = URLSession(configuration: cfg)
        }
    }

    public func objectURL(for relativePath: String) throws -> URL {
        let base = try config.validatedEndpointURL()
        let key = try config.objectKey(for: relativePath)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw S3SyncError.invalidEndpoint
        }
        let cleanBucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if config.usePathStyle {
            let parts = ([basePath, cleanBucket, key]).filter { !$0.isEmpty }
            components.path = "/" + parts.joined(separator: "/")
        } else {
            guard let host = components.host else { throw S3SyncError.invalidEndpoint }
            components.host = "\(cleanBucket).\(host)"
            let parts = ([basePath, key]).filter { !$0.isEmpty }
            components.path = "/" + parts.joined(separator: "/")
        }
        guard let url = components.url else { throw S3SyncError.invalidEndpoint }
        return url
    }

    public func bucketListURL(prefix: String, maxKeys: Int, continuationToken: String? = nil) throws -> URL {
        let base = try config.validatedEndpointURL()
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw S3SyncError.invalidEndpoint
        }
        let cleanBucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if config.usePathStyle {
            let parts = ([basePath, cleanBucket]).filter { !$0.isEmpty }
            components.path = "/" + parts.joined(separator: "/")
        } else {
            guard let host = components.host else { throw S3SyncError.invalidEndpoint }
            components.host = "\(cleanBucket).\(host)"
            components.path = basePath.isEmpty ? "/" : "/" + basePath
        }
        let fullPrefix = prefix.isEmpty ? config.normalizedPrefix + "/" : config.normalizedPrefix + "/" + prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var queryItems = [
            URLQueryItem(name: "list-type", value: "2"),
            URLQueryItem(name: "max-keys", value: String(min(max(1, maxKeys), 1000))),
            URLQueryItem(name: "prefix", value: fullPrefix)
        ]
        if let continuationToken, !continuationToken.isEmpty {
            queryItems.append(URLQueryItem(name: "continuation-token", value: continuationToken))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw S3SyncError.invalidEndpoint }
        return url
    }

    public func headObject(relativePath: String) async throws -> SyncObjectMetadata {
        var req = URLRequest(url: try objectURL(for: relativePath))
        req.httpMethod = "HEAD"
        try AWSV4Signer.sign(request: &req, payload: Data(), accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: config.normalizedRegion)
        let (_, http) = try await performBoundedRequest(req, maxBytes: 4096)
        if http.statusCode == 404 { return .missing }
        try validateHTTPStatus(http.statusCode)
        return metadata(from: http)
    }

    public func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata) {
        var req = URLRequest(url: try objectURL(for: relativePath))
        req.httpMethod = "GET"
        try AWSV4Signer.sign(request: &req, payload: Data(), accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: config.normalizedRegion)
        let (data, http) = try await performBoundedRequest(req, maxBytes: maxBytes)
        if http.statusCode == 404 { throw S3SyncError.notFound }
        try validateHTTPStatus(http.statusCode)
        return (data, metadata(from: http))
    }

    public func putObject(
        relativePath: String,
        data: Data,
        contentType: String,
        ifMatch: String?,
        ifNoneMatch: String?
    ) async throws -> SyncObjectMetadata {
        var req = URLRequest(url: try objectURL(for: relativePath))
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let ifMatch, !ifMatch.isEmpty {
            req.setValue(ifMatch, forHTTPHeaderField: "If-Match")
        }
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        req.httpBody = data
        try AWSV4Signer.sign(request: &req, payload: data, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: config.normalizedRegion)
        let (_, http) = try await performBoundedRequest(req, maxBytes: 4096)
        try validateHTTPStatus(http.statusCode)
        return metadata(from: http)
    }

    public func listObjects(prefix: String, maxKeys: Int = 1000) async throws -> [String] {
        let limit = max(1, maxKeys)
        let maxPages = 200
        let basePrefix = config.normalizedPrefix + "/"
        var collected: [String] = []
        var continuationToken: String? = nil
        var seenTokens = Set<String>()
        let maximumRetainedBytes = 8 * 1024 * 1024
        var retainedBytes = 0

        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let remaining = limit - collected.count
            guard remaining > 0 else { break }
            let pageLimit = min(remaining, 1000)
            var req = URLRequest(url: try bucketListURL(prefix: prefix, maxKeys: pageLimit, continuationToken: continuationToken))
            req.httpMethod = "GET"
            try AWSV4Signer.sign(request: &req, payload: Data(), accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: config.normalizedRegion)
            let (data, http) = try await performBoundedRequest(req, maxBytes: 4 * 1024 * 1024)
            try validateHTTPStatus(http.statusCode)
            let page = try Self.parseListObjectsV2PageStrict(from: data)
            guard page.keys.count <= pageLimit else { throw S3SyncError.invalidResponse }
            for key in page.keys {
                guard key.hasPrefix(basePrefix) else { throw S3SyncError.invalidResponse }
                let bytes = key.utf8.count
                guard bytes <= maximumRetainedBytes - retainedBytes else { throw S3SyncError.payloadTooLarge }
                retainedBytes += bytes
                collected.append(String(key.dropFirst(basePrefix.count)))
                if collected.count >= limit { break }
            }
            if collected.count >= limit || !page.isTruncated { return collected }
            guard let nextToken = page.nextContinuationToken, !nextToken.isEmpty,
                  seenTokens.insert(nextToken).inserted else { throw S3SyncError.invalidResponse }
            let tokenBytes = nextToken.utf8.count
            guard tokenBytes <= maximumRetainedBytes - retainedBytes else { throw S3SyncError.payloadTooLarge }
            retainedBytes += tokenBytes
            continuationToken = nextToken
        }
        throw S3SyncError.invalidResponse
    }

    public func deleteObject(relativePath: String, ifMatch: String?) async throws {
        var req = URLRequest(url: try objectURL(for: relativePath))
        req.httpMethod = "DELETE"
        if let ifMatch, !ifMatch.isEmpty {
            req.setValue(ifMatch, forHTTPHeaderField: "If-Match")
        }
        try AWSV4Signer.sign(request: &req, payload: Data(), accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: config.normalizedRegion)
        let (_, http) = try await performBoundedRequest(req, maxBytes: 4096)
        if http.statusCode == 404 { return }
        try validateHTTPStatus(http.statusCode)
    }

    private func performBoundedRequest(_ req: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        do {
            try await validateBeforeRequest?()
            let result = try await BoundedHTTPDataReader.data(
                for: req,
                session: session,
                maxBytes: maxBytes,
                errorMaxBytes: 0,
                truncateErrorBody: true,
                redirectPolicy: .disallow
            )
            try await validateBeforeRequest?()
            return result
        } catch BoundedHTTPDataError.payloadTooLarge {
            throw S3SyncError.payloadTooLarge
        } catch BoundedHTTPDataError.nonHTTPResponse {
            throw S3SyncError.invalidResponse
        }
    }

    public static func parseListObjectsV2Keys(from xmlData: Data) -> [String] {
        parseListObjectsV2Page(from: xmlData).keys
    }

    public static func parseListObjectsV2Page(from xmlData: Data) -> S3ListObjectsPage {
        (try? parseListObjectsV2PageStrict(from: xmlData))
            ?? S3ListObjectsPage(keys: [], isTruncated: false, nextContinuationToken: nil)
    }

    public static func parseListObjectsV2PageStrict(from xmlData: Data) throws -> S3ListObjectsPage {
        // ListObjectsV2 uses UTF-8. Validate the complete bounded page before SAX processing.
        guard xmlData.count <= 4 * 1024 * 1024, !xmlData.contains(0),
              let text = String(data: xmlData, encoding: .utf8), !text.contains("<!DOCTYPE") else {
            throw S3SyncError.invalidResponse
        }
        let parser = S3ListKeysXMLParser()
        let xml = XMLParser(data: xmlData)
        xml.delegate = parser
        xml.shouldProcessNamespaces = false
        xml.shouldResolveExternalEntities = false
        xml.externalEntityResolvingPolicy = .never
        guard xml.parse(), xml.parserError == nil, !parser.exceededBounds else {
            throw S3SyncError.invalidResponse
        }
        return S3ListObjectsPage(
            keys: parser.keys,
            isTruncated: parser.isTruncated,
            nextContinuationToken: parser.nextContinuationToken
        )
    }

    private func validateHTTPStatus(_ code: Int) throws {
        switch code {
        case 200..<300: return
        case 300..<400: throw S3SyncError.crossOriginRedirect
        case 401, 403: throw S3SyncError.unauthorized
        case 404: throw S3SyncError.notFound
        case 409, 412: throw S3SyncError.preconditionFailed
        default: throw S3SyncError.httpError(code)
        }
    }

    private func metadata(from http: HTTPURLResponse) -> SyncObjectMetadata {
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let len = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let mod = http.value(forHTTPHeaderField: "Last-Modified").flatMap(HTTPDateParser.parseRFC1123)
        return SyncObjectMetadata(exists: true, etag: etag, lastModified: mod, contentLength: len)
    }
}

private final class S3ListKeysXMLParser: NSObject, XMLParserDelegate {
    var keys: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?
    private var depth = 0
    private var inContents = false
    private var activeField: String?
    private var currentText = ""
    private var currentTextBytes = 0
    private(set) var exceededBounds = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        depth += 1
        guard depth <= 32 else {
            exceededBounds = true
            parser.abortParsing()
            return
        }
        if elementName == "Contents" {
            inContents = true
        } else if inContents && elementName == "Key" {
            activeField = "Key"
            currentText = ""
            currentTextBytes = 0
        } else if !inContents && (elementName == "IsTruncated" || elementName == "NextContinuationToken") {
            activeField = elementName
            currentText = ""
            currentTextBytes = 0
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        exceededBounds = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        exceededBounds = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let activeField else { return }
        let limit = activeField == "Key" ? 1_024 : (activeField == "NextContinuationToken" ? 16_384 : 32)
        let bytes = string.utf8.count
        guard bytes <= limit - currentTextBytes else {
            exceededBounds = true
            parser.abortParsing()
            return
        }
        currentTextBytes += bytes
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        depth -= 1
        if elementName == "Key" && activeField == "Key" {
            activeField = nil
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard keys.count < 1_000 else { exceededBounds = true; parser.abortParsing(); return }
                keys.append(trimmed)
            }
        } else if elementName == "IsTruncated" && activeField == "IsTruncated" {
            activeField = nil
            isTruncated = currentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        } else if elementName == "NextContinuationToken" && activeField == "NextContinuationToken" {
            activeField = nil
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            nextContinuationToken = trimmed.isEmpty ? nil : trimmed
        } else if elementName == "Contents" {
            inContents = false
        }
    }
}
