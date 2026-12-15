import AuthenticationServices
import Foundation
import Network
import FugueCore

@MainActor
final class ChatGPTAuthorization {
    private let state = ChatGPTWebAuthentication.generateStateNonce()
    private let nonce = ChatGPTWebAuthentication.generateStateNonce()
    private let pkce = ChatGPTWebAuthentication.generatePKCEPair()
    private var listener: NWListener?
    private var browser: ASWebAuthenticationSession?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var connectionOrder: [ObjectIdentifier] = []
    private var validatedConnections: Set<ObjectIdentifier> = []
    private var connectionTimeouts: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let connectionReadTimeout: Duration
    private let maximumConnectionCount: Int
    var activeConnectionCount: Int { connections.count }
    private var result: CheckedContinuation<URL, Error>?
    private var timeout: Task<Void, Never>?
    private var redirect: URL?

    init(connectionReadTimeout: Duration = .seconds(10), maximumConnectionCount: Int = 8) {
        self.connectionReadTimeout = connectionReadTimeout
        self.maximumConnectionCount = max(1, maximumConnectionCount)
    }

    func signIn(previous: ChatGPTPlanSession?) async throws -> ChatGPTPlanSession {
        let (callback, redirect) = try await authorizeInBrowser(previous: previous)
        let (code, clientID) = try Self.grant(callback: callback, redirect: redirect, state: state, previousID: previous?.clientID)
        try Task.checkCancellation()
        let tokens = try await ChatGPTPlan.tokens(["grant_type": "authorization_code", "code": code, "client_id": clientID,
                                                  "redirect_uri": redirect.absoluteString, "code_verifier": pkce.verifier])
        guard let idToken = tokens.id_token, let refresh = tokens.refresh_token, !refresh.isEmpty else { throw ChatGPTPlanError.authorization }
        let identity = try await ChatGPTIdentity.verify(idToken, clientID: clientID, nonce: nonce)
        guard previous == nil || identity.sub == previous?.subject else { throw ChatGPTPlanError.authorization }
        let scopes = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
        guard scopes.contains(ChatGPTPlan.scope) else { throw ChatGPTPlanError.permission }
        return ChatGPTPlanSession(clientID: clientID, subject: identity.sub, email: identity.email, idToken: idToken,
                                  accessToken: tokens.access_token, refreshToken: refresh,
                                  expiresAt: Date().addingTimeInterval(TimeInterval(tokens.expires_in)), scopes: scopes)
    }

    func authorizeInBrowser(previous: ChatGPTPlanSession?, present: (@MainActor @Sendable (URL) -> Void)? = nil) async throws -> (URL, URL) {
        try ChatGPTPlan.requireEnabled()
        let hostID = try Self.hostID()
        let callback = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result = continuation
                do {
                    try Task.checkCancellation()
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    listener.newConnectionHandler = { [weak self] connection in
                        MainActor.assumeIsolated { self?.accept(connection) }
                    }
                    listener.stateUpdateHandler = { [weak self] status in
                        MainActor.assumeIsolated {
                            guard let self, self.result != nil else { return }
                            switch status {
                            case .ready:
                                guard let port = self.listener?.port else { self.finish(.failure(ChatGPTPlanError.authorization)); return }
                                self.startBrowser(port: port, previous: previous, hostID: hostID, present: present)
                            case .failed(let error): self.finish(.failure(error))
                            default: break
                            }
                        }
                    }
                    listener.start(queue: .main)
                    timeout = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(300))
                        if !Task.isCancelled { self?.finish(.failure(URLError(.timedOut))) }
                    }
                } catch { finish(.failure(error)) }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
        guard let redirect else { throw ChatGPTPlanError.authorization }
        return (callback, redirect)
    }

    private static func hostID() throws -> String {
        let key = "chatgpt-plan-host-id"
        let store = KeychainService.shared
        if !store.loadSecret(account: key).isEmpty { return store.loadSecret(account: key) }
        let value = "urn:uuid:" + UUID().uuidString.lowercased()
        guard store.restoreSecretIfMissing(value, account: key) else { throw ChatGPTPlanError.storage }
        let saved = store.loadSecret(account: key)
        guard !saved.isEmpty else { throw ChatGPTPlanError.storage }
        return saved
    }

    private func startBrowser(port: NWEndpoint.Port, previous: ChatGPTPlanSession?, hostID: String, present: (@MainActor @Sendable (URL) -> Void)?) {
        guard browser == nil else { return }
        let redirect = URL(string: "http://127.0.0.1:\(port.rawValue)/auth/callback")!
        self.redirect = redirect
        var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        var fields = ["client_id": previous?.clientID ?? ChatGPTPlan.registration, "response_type": "code",
                      "scope": "openid profile email offline_access resource.invoke " + ChatGPTPlan.scope,
                      "ext_agent_host_id": hostID, "nonce": nonce, "state": state, "resource": ChatGPTPlan.resource,
                      "redirect_uri": redirect.absoluteString, "code_challenge_method": "S256", "code_challenge": pkce.challenge]
        if let previous {
            if !previous.idToken.isEmpty { fields["id_token_hint"] = previous.idToken }
        } else { fields["agent_name_hint"] = "Fugue" }
        url.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let authorizationURL = url.url else { finish(.failure(ChatGPTPlanError.authorization)); return }
        if let present { present(authorizationURL); return }
        let browser = ASWebAuthenticationSession(url: authorizationURL, callbackURLScheme: nil) { [weak self] _, error in
            Task { @MainActor in
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    self?.finish(.failure(CancellationError()))
                } else { self?.finish(.failure(error ?? ChatGPTPlanError.authorization)) }
            }
        }
        browser.presentationContextProvider = ChatGPTWebAuthentication.shared
        self.browser = browser
        if !browser.start() { finish(.failure(ChatGPTPlanError.authorization)) }
    }

    static func grant(callback: URL, redirect: URL, state: String, previousID: String?) throws -> (String, String) {
        guard var parsed = URLComponents(url: callback, resolvingAgainstBaseURL: false), parsed.fragment == nil else {
            throw ChatGPTPlanError.authorization
        }
        let items = parsed.queryItems ?? []
        parsed.query = nil
        func single(_ name: String) -> String? {
            let values = items.filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        guard parsed.url == redirect, single("state") == state else { throw ChatGPTPlanError.authorization }
        if items.contains(where: { $0.name == "error" }) { throw ChatGPTPlanError.permission }
        let client = items.contains(where: { $0.name == "client_id" }) ? single("client_id") : previousID
        guard let client, client.hasPrefix("oaiapp_"), previousID == nil || client == previousID,
              let code = single("code"), !code.isEmpty else { throw ChatGPTPlanError.authorization }
        return (code, client)
    }

    private func accept(_ connection: NWConnection) {
        guard result != nil else { connection.cancel(); return }
        if connections.count >= maximumConnectionCount {
            guard let oldest = connectionOrder.first(where: { !validatedConnections.contains($0) }),
                  let stale = connections[oldest] else { connection.cancel(); return }
            close(stale)
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connectionOrder.append(id)
        connectionTimeouts[id] = Task { [weak self, weak connection] in
            guard let self else { return }
            try? await Task.sleep(for: self.connectionReadTimeout)
            guard !Task.isCancelled, let connection else { return }
            self.close(connection)
        }
        connection.start(queue: .main)
        read(connection, prefix: Data())
    }

    private func read(_ connection: NWConnection, prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, self.result != nil,
                      self.connections[ObjectIdentifier(connection)] != nil else { connection.cancel(); return }
                let bytes = prefix + (data ?? Data())
                guard error == nil, bytes.count <= 16384 else { self.close(connection); return }
                guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                    if complete { self.close(connection) } else { self.read(connection, prefix: bytes) }
                    return
                }
                let line = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")[0].split(separator: " ")
                guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/auth/callback?"),
                      let redirect = self.redirect, let callback = URL(string: String(line[1]), relativeTo: redirect)?.absoluteURL,
                      URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.filter({ $0.name == "state" }).map(\.value) == [self.state] else {
                    self.close(connection); return
                }
                self.validatedConnections.insert(ObjectIdentifier(connection))
                connection.send(content: Self.callbackReceipt(), completion: .contentProcessed { [weak self] _ in
                    MainActor.assumeIsolated { self?.finish(.success(callback)) }
                })
            }
        }
    }

    /// Acknowledges only receipt of the callback, not successful token exchange.
    /// It must never interpolate the request URL or any authorization parameters.
    static func callbackReceipt() -> Data {
        let message = String(localized: "授权响应已收到，请返回夜奔查看结果。", table: "ChatGPTConnection")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let html = "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>Fugue</title></head><body><main><p>\(message)</p></main></body></html>"
        let contents = Data(html.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(contents.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; base-uri 'none'; frame-ancestors 'none'\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + contents
    }

    private func close(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connectionTimeouts.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)
        connectionOrder.removeAll { $0 == id }
        validatedConnections.remove(id)
        connection.cancel()
    }

    private func finish(_ outcome: Result<URL, Error>) {
        guard let continuation = result else { return }
        result = nil
        timeout?.cancel()
        listener?.cancel()
        for task in connectionTimeouts.values { task.cancel() }
        connectionTimeouts.removeAll()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        connectionOrder.removeAll()
        validatedConnections.removeAll()
        browser?.cancel()
        continuation.resume(with: outcome)
    }
}
