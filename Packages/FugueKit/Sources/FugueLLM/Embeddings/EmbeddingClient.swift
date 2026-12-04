import Accelerate
import Foundation
import FugueCore

public enum EmbeddingError: LocalizedError, Equatable, Sendable {
    case unsupportedProtocol
    case invalidEndpoint
    case emptyInputs
    case httpError(Int, String?)
    case invalidResponse
    case dimensionMismatch
    case payloadTooLarge

    public var errorDescription: String? {
        switch self {
        case .unsupportedProtocol:
            return String(localized: "当前协议不支持向量接口，请选择 OpenAI 兼容或 Gemini 服务商。")
        case .invalidEndpoint:
            return String(localized: "向量接口地址无效。")
        case .emptyInputs:
            return String(localized: "没有需要计算向量的文本。")
        case .httpError(let code, let detail):
            if let detail, !detail.isEmpty {
                return String(localized: "向量计算请求失败（HTTP \(code)）：\(detail)")
            }
            return String(localized: "向量计算请求失败（HTTP \(code)）。")
        case .invalidResponse:
            return String(localized: "无法解析向量接口返回的数据。")
        case .dimensionMismatch:
            return String(localized: "返回的向量数量或维度与输入不匹配。")
        case .payloadTooLarge:
            return String(localized: "向量响应超过安全体积限制。")
        }
    }
}

public struct EmbeddingRequest: Sendable {
    public let protocolType: APIProtocolType
    public let baseURL: String
    public let apiKey: String
    public let customHeaders: [CustomHeader]
    public let modelID: String
    public let inputs: [String]

    public init(
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        customHeaders: [CustomHeader] = [],
        modelID: String,
        inputs: [String]
    ) {
        self.protocolType = protocolType
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.customHeaders = customHeaders
        self.modelID = modelID
        self.inputs = inputs
    }
}

public enum VectorSimilarity {
    /// Returns a unit-normalized L2 copy of `vector`, or `nil` if the norm is zero/non-finite.
    public static func unitNormalized(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        let sqNorm = vDSP.dot(vector, vector)
        guard sqNorm.isFinite, sqNorm > 0 else { return nil }
        let norm = sqrt(sqNorm)
        guard norm.isFinite, norm > 0 else { return nil }
        return vDSP.divide(vector, norm)
    }

    /// Computes cosine similarity using Accelerate `vDSP.dot`.
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        let dot = vDSP.dot(a, b)
        let normA = sqrt(vDSP.dot(a, a))
        let normB = sqrt(vDSP.dot(b, b))
        let denom = normA * normB
        guard denom.isFinite, denom > 0 else { return 0 }
        let result = Double(dot / denom)
        return result.isFinite ? result : 0
    }

    /// Fast dot product when `unitQuery` is already L2-normalized.
    public static func cosineWithUnitQuery(_ unitQuery: [Float], candidate: [Float]) -> Double {
        guard unitQuery.count == candidate.count, !unitQuery.isEmpty else { return 0 }
        let norm = sqrt(vDSP.dot(candidate, candidate))
        guard norm.isFinite, norm > 0 else { return 0 }
        let dot = vDSP.dot(unitQuery, candidate)
        let score = Double(dot / norm)
        return score.isFinite ? score : 0
    }
}

public enum EmbeddingClient {
    public static let maximumResponseBytes = 16 * 1024 * 1024
    public static let defaultBatchSize = 32

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.urlCredentialStorage = nil
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    public static func endpointURL(baseURL: String, protocolType: APIProtocolType, modelID: String) throws -> URL {
        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw EmbeddingError.invalidEndpoint }
        let forceRaw = raw.hasSuffix("#")
        let stripped = (forceRaw ? String(raw.dropLast()) : raw).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let base = URL(string: stripped), base.host != nil else {
            throw EmbeddingError.invalidEndpoint
        }
        switch protocolType {
        case .openAICompatible, .openAIResponses:
            if forceRaw { return base }
            if stripped.hasSuffix("/embeddings") {
                return base
            }
            if stripped.hasSuffix("/v1") || stripped.range(of: #"/v\d+(beta)?$"#, options: .regularExpression) != nil {
                guard let url = URL(string: stripped + "/embeddings") else { throw EmbeddingError.invalidEndpoint }
                return url
            }
            guard let url = URL(string: stripped + "/v1/embeddings") else { throw EmbeddingError.invalidEndpoint }
            return url
        case .gemini:
            if forceRaw { return base }
            let cleanModel = modelID.hasPrefix("models/") ? modelID : "models/\(modelID)"
            guard let encoded = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let url = URL(string: stripped + "/\(encoded):batchEmbedContents") else {
                throw EmbeddingError.invalidEndpoint
            }
            return url
        case .anthropic:
            throw EmbeddingError.unsupportedProtocol
        }
    }

    public static func embed(_ request: EmbeddingRequest, session: URLSession? = nil) async throws -> [[Float]] {
        guard !request.inputs.isEmpty else { throw EmbeddingError.emptyInputs }
        let url = try endpointURL(baseURL: request.baseURL, protocolType: request.protocolType, modelID: request.modelID)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let cleanKey = EndpointRedactor.sanitizedAPIKey(request.apiKey)

        switch request.protocolType {
        case .openAICompatible, .openAIResponses:
            if !cleanKey.isEmpty {
                urlRequest.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
            }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": request.modelID,
                "input": request.inputs
            ])
        case .gemini:
            if !cleanKey.isEmpty {
                urlRequest.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
            }
            let resourceModel = request.modelID.hasPrefix("models/") ? request.modelID : "models/\(request.modelID)"
            let batchRequests: [[String: Any]] = request.inputs.map { text in
                [
                    "model": resourceModel,
                    "content": ["parts": [["text": text]]]
                ]
            }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: ["requests": batchRequests])
        case .anthropic:
            throw EmbeddingError.unsupportedProtocol
        }

        LLMHTTPPolicy.applyCustomHeaders(request.customHeaders, to: &urlRequest)
        let (bytes, response) = try await (session ?? Self.session).bytes(for: urlRequest, delegate: EmbeddingNoRedirectDelegate())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw EmbeddingError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            var errData = Data()
            do {
                for try await b in bytes {
                    errData.append(b)
                    if errData.count >= 2048 { break }
                }
            } catch {}
            let detail = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw EmbeddingError.httpError(http.statusCode, detail.isEmpty ? nil : String(detail.prefix(200)))
        }
        guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
            throw EmbeddingError.payloadTooLarge
        }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumResponseBytes else { throw EmbeddingError.payloadTooLarge }
            data.append(byte)
        }

        switch request.protocolType {
        case .openAICompatible, .openAIResponses:
            return try decodeOpenAI(data, expectedCount: request.inputs.count)
        case .gemini:
            return try decodeGemini(data, expectedCount: request.inputs.count)
        case .anthropic:
            throw EmbeddingError.unsupportedProtocol
        }
    }

    public static func decodeOpenAI(_ data: Data, expectedCount: Int) throws -> [[Float]] {
        struct Response: Decodable {
            struct Item: Decodable {
                var index: Int
                var embedding: [Float]
            }
            var data: [Item]
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw EmbeddingError.invalidResponse
        }
        let sorted = decoded.data.sorted { $0.index < $1.index }
        guard sorted.count == expectedCount, sorted.allSatisfy({ !$0.embedding.isEmpty }) else {
            throw EmbeddingError.dimensionMismatch
        }
        return sorted.map(\.embedding)
    }

    public static func decodeGemini(_ data: Data, expectedCount: Int) throws -> [[Float]] {
        struct Response: Decodable {
            struct Item: Decodable {
                var values: [Float]
            }
            var embeddings: [Item]
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw EmbeddingError.invalidResponse
        }
        guard decoded.embeddings.count == expectedCount, decoded.embeddings.allSatisfy({ !$0.values.isEmpty }) else {
            throw EmbeddingError.dimensionMismatch
        }
        return decoded.embeddings.map(\.values)
    }
}

private final class EmbeddingNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
