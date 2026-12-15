import Foundation
import FugueCore

/// A registration belongs to one account and workspace on this installation.
struct ChatGPTPlanSession: Codable, Equatable, Sendable {
    struct AuthorizationIdentity: Equatable, Sendable {
        let clientID: String
        let subject: String
        let revision: UUID?
    }
    let clientID: String
    let subject: String
    let email: String?
    var idToken: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scopes: Set<String>
    /// Changes on an explicit authorization transition, not an ordinary token refresh.
    var authorizationRevision: UUID? = nil
    var authorizationIdentity: AuthorizationIdentity {
        AuthorizationIdentity(clientID: clientID, subject: subject, revision: authorizationRevision)
    }

    func signedOut() -> Self {
        var copy = self
        copy.accessToken = ""
        copy.refreshToken = ""
        copy.idToken = ""
        copy.scopes = []
        copy.authorizationRevision = UUID()
        return copy
    }

    static func account(_ id: UUID) -> String { "chatgpt-plan/" + id.uuidString }
    static func load(_ id: UUID, store: any CredentialsStore = KeychainService.shared) -> Self? {
        let raw = store.loadSecret(account: account(id))
        return try? JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
    static func requireUnchanged(_ previous: Self?, id: UUID, store: any CredentialsStore = KeychainService.shared) throws {
        let current = load(id, store: store)
        guard (previous == nil) == (current == nil), previous?.clientID == current?.clientID,
              previous?.subject == current?.subject, previous?.authorizationRevision == current?.authorizationRevision else {
            throw ChatGPTPlanError.expired
        }
    }
    func save(_ id: UUID, store: any CredentialsStore = KeychainService.shared) throws {
        let value = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        guard store.saveSecret(value, account: Self.account(id)) else { throw ChatGPTPlanError.storage }
    }
}

enum ChatGPTPlanError: Error, LocalizedError {
    case disabled, authorization, permission, expired, storage, models, service(Int)
    var errorDescription: String? {
        switch self {
        case .disabled: String(localized: "此版本未开放 ChatGPT 套餐接入，可改用 API 密钥。", table: "ChatGPTConnection")
        case .authorization: String(localized: "无法验证 ChatGPT 登录，请重试。", table: "ChatGPTConnection")
        case .permission: String(localized: "请在 ChatGPT 授权页面允许夜奔使用订阅额度。", table: "ChatGPTConnection")
        case .expired: String(localized: "ChatGPT 授权已失效，请重新连接。", table: "ChatGPTConnection")
        case .storage: String(localized: "无法保存到本机钥匙串，请重试。", table: "ChatGPTConnection")
        case .models: String(localized: "这个账号暂时没有可用的订阅模型。", table: "ChatGPTConnection")
        case .service(let status): String(localized: "ChatGPT 请求失败（HTTP \(status)）。", table: "ChatGPTConnection")
        }
    }
}

enum ChatGPTPlan {
    static let resource = "https://api.openai.com/v1"
    static let scope = "chatgpt.tokens.use.direct"
    static let registration = "dynamic_agent_client"
    static let protocolMarker = "chatgpt_plan_responses"
    static let isEnabled = enablesPlan(Bundle.main.object(forInfoDictionaryKey: "IOSBoxChatGPTPlanEnabled"))

    static func enablesPlan(_ value: Any?) -> Bool { (value as? String) == "YES" }

    static func requireEnabled() throws {
        guard isEnabled else { throw ChatGPTPlanError.disabled }
    }
    static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    struct Tokens: Decodable, Sendable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: Int
        let scope: String?
        let token_type: String
    }

    static func tokens(_ parameters: [String: String]) async throws -> Tokens {
        try ChatGPTPlan.requireEnabled()
        var fields = parameters
        fields["resource"] = resource
        var request = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form(fields)
        let (data, response) = try await BoundedHTTPDataReader.data(for: request, session: http, maxBytes: 128 * 1024)
        if response.statusCode == 400, (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "invalid_grant" {
            throw ChatGPTPlanError.expired
        }
        guard response.statusCode == 200 else { throw ChatGPTPlanError.service(response.statusCode) }
        let tokens = try JSONDecoder().decode(Tokens.self, from: data)
        guard tokens.token_type.lowercased() == "bearer", !tokens.access_token.isEmpty, tokens.expires_in > 0 else {
            throw ChatGPTPlanError.authorization
        }
        return tokens
    }

    static func revoke(_ saved: ChatGPTPlanSession) async throws {
        let discovery = URLRequest(url: URL(string: "https://auth.openai.com/.well-known/openid-configuration")!)
        let (data, response) = try await BoundedHTTPDataReader.data(for: discovery, session: http, maxBytes: 128 * 1024)
        guard response.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = object["revocation_endpoint"] as? String, let url = URL(string: address),
              url.scheme == "https", url.host == "auth.openai.com", url.port == nil, url.user == nil,
              url.password == nil else { throw ChatGPTPlanError.authorization }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form(["token": saved.refreshToken, "token_type_hint": "refresh_token", "client_id": saved.clientID])
        let (_, reply) = try await BoundedHTTPDataReader.data(for: request, session: http, maxBytes: 4096)
        guard reply.statusCode == 200 else { throw ChatGPTPlanError.service(reply.statusCode) }
    }

    private static func form(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return Data(fields.sorted { $0.key < $1.key }.map {
            $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&").utf8)
    }

    static func catalog(for id: UUID, validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil) async throws -> [ModelSpec] {
        try await validateBeforeSending?()
        let token = try await ChatGPTPlanTokens.shared.accessToken(for: id)
        try await validateBeforeSending?()
        do { return try await catalog(accessToken: token) }
        catch ChatGPTPlanError.service(401) {
            try Task.checkCancellation()
            try await validateBeforeSending?()
            let replacement = try await ChatGPTPlanTokens.shared.accessToken(for: id, rejecting: token)
            try await validateBeforeSending?()
            return try await catalog(accessToken: replacement)
        }
    }

    static func catalog(accessToken: String) async throws -> [ModelSpec] {
        try ChatGPTPlan.requireEnabled()
        var request = URLRequest(url: URL(string: resource + "/models")!)
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        let (data, response) = try await BoundedHTTPDataReader.data(for: request, session: http, maxBytes: 2 * 1024 * 1024)
        guard response.statusCode == 200 else { throw ChatGPTPlanError.service(response.statusCode) }
        return try parseModels(data)
    }

    static func parseModels(_ data: Data) throws -> [ModelSpec] {
        struct Catalog: Decodable {
            struct Model: Decodable { let slug: String; let display_name: String?; let visibility: String }
            let models: [Model]
        }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        var seen = Set<String>()
        let models = catalog.models.filter { $0.visibility == "list" && !$0.slug.isEmpty && seen.insert($0.slug).inserted }
            .map { ModelSpec(id: $0.slug, displayName: $0.display_name ?? $0.slug,
                             supportsReasoning: ModelSpec.inferReasoningSupport(modelID: $0.slug)) }
        guard !models.isEmpty else { throw ChatGPTPlanError.models }
        return models
    }
}

/// Deduplicates rotating refresh grants and prevents a late response from reviving a disconnected account.
actor ChatGPTPlanTokens {
    static let shared = ChatGPTPlanTokens()
    private struct RefreshFlight {
        let id: UUID
        let identity: ChatGPTPlanSession.AuthorizationIdentity
        var waiters: [UUID: CheckedContinuation<Void, Error>]
    }
    private var refreshing: [UUID: RefreshFlight] = [:]

    private let refresh: @Sendable (ChatGPTPlanSession) async throws -> ChatGPTPlan.Tokens

    init(refresh: @escaping @Sendable (ChatGPTPlanSession) async throws -> ChatGPTPlan.Tokens = { saved in
        try await ChatGPTPlan.tokens(["grant_type": "refresh_token", "client_id": saved.clientID,
                                      "refresh_token": saved.refreshToken])
    }) { self.refresh = refresh }

    func accessToken(for id: UUID, rejecting rejectedToken: String? = nil) async throws -> String {
        try ChatGPTPlan.requireEnabled()
        try Task.checkCancellation()
        var saved = try currentSession(for: id)
        let identity = saved.authorizationIdentity
        if refreshing[id]?.identity != identity,
           saved.accessToken != rejectedToken, !saved.accessToken.isEmpty,
           saved.expiresAt.timeIntervalSinceNow > 60 { return saved.accessToken }

        // If a shared flight returns the token this caller already knows was rejected,
        // refresh the current generation once more, without parallel use of a rotating grant.
        for _ in 0..<2 {
            try await awaitRefresh(for: id, session: saved)
            try Task.checkCancellation()
            saved = try currentSession(for: id, matching: identity)
            if saved.accessToken != rejectedToken, !saved.accessToken.isEmpty,
               saved.expiresAt > Date() { return saved.accessToken }
        }
        throw ChatGPTPlanError.service(401)
    }

    private func currentSession(
        for id: UUID, matching identity: ChatGPTPlanSession.AuthorizationIdentity? = nil
    ) throws -> ChatGPTPlanSession {
        guard let saved = ChatGPTPlanSession.load(id),
              identity == nil || saved.authorizationIdentity == identity else { throw ChatGPTPlanError.expired }
        guard saved.scopes.contains(ChatGPTPlan.scope) else { throw ChatGPTPlanError.permission }
        guard !saved.refreshToken.isEmpty else { throw ChatGPTPlanError.expired }
        return saved
    }

    private func awaitRefresh(for account: UUID, session: ChatGPTPlanSession) async throws {
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let identity = session.authorizationIdentity
                if let pending = refreshing[account], pending.identity == identity {
                    refreshing[account]?.waiters[waiter] = continuation
                    return
                }
                if let previous = refreshing.removeValue(forKey: account) {
                    for value in previous.waiters.values { value.resume(throwing: ChatGPTPlanError.expired) }
                }
                let flight = UUID()
                refreshing[account] = RefreshFlight(id: flight, identity: identity, waiters: [waiter: continuation])
                // A rotating grant still needs to be saved when an individual caller cancels.
                Task {
                    let result: Result<Void, Error>
                    do {
                        try await refreshAndSave(session, for: account)
                        result = .success(())
                    } catch { result = .failure(error) }
                    finish(account: account, flight: flight, result: result)
                }
            }
        } onCancel: {
            Task { await self.cancel(waiter: waiter, account: account) }
        }
    }

    private func cancel(waiter: UUID, account: UUID) {
        refreshing[account]?.waiters.removeValue(forKey: waiter)?.resume(throwing: CancellationError())
    }

    private func finish(account: UUID, flight: UUID, result: Result<Void, Error>) {
        guard refreshing[account]?.id == flight, let pending = refreshing.removeValue(forKey: account) else { return }
        for value in pending.waiters.values { value.resume(with: result) }
    }

    private func refreshAndSave(_ saved: ChatGPTPlanSession, for id: UUID) async throws {
        let result: ChatGPTPlan.Tokens
        do { result = try await refresh(saved) }
        catch ChatGPTPlanError.expired {
            try await MainActor.run {
                if ChatGPTPlanSession.load(id) == saved { try saved.signedOut().save(id) }
            }
            throw ChatGPTPlanError.expired
        }
        var updated = saved
        updated.accessToken = result.access_token
        updated.refreshToken = result.refresh_token ?? saved.refreshToken
        updated.expiresAt = Date().addingTimeInterval(TimeInterval(result.expires_in))
        if let scope = result.scope { updated.scopes = Set(scope.split(separator: " ").map(String.init)) }
        try await MainActor.run {
            guard ChatGPTPlanSession.load(id) == saved else { throw ChatGPTPlanError.expired }
            try updated.save(id)
        }
        guard updated.scopes.contains(ChatGPTPlan.scope) else { throw ChatGPTPlanError.permission }
    }
}
