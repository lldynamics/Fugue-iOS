import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

enum OpenRouterOAuthError: LocalizedError {
    case cancelled
    case missingCallbackCode
    case exchangeFailed(String)
    case invalidKeyResponse

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return nil
        case .missingCallbackCode:
            return String(localized: "未从授权回调中获取到有效授权码，请重试。")
        case .exchangeFailed(let detail):
            return detail.isEmpty
                ? String(localized: "向 OpenRouter 换取 API Key 失败，请稍后重试。")
                : String(localized: "授权换取 Key 失败：\(detail)")
        case .invalidKeyResponse:
            return String(localized: "OpenRouter 未返回有效的 API Key。")
        }
    }
}

@MainActor
final class OpenRouterOAuthCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = OpenRouterOAuthCoordinator()
    nonisolated static let callbackScheme = "iosbox"
    nonisolated static let callbackURLString = "iosbox://openrouter-oauth"

    private var activeSession: ASWebAuthenticationSession?
    private var activeGate: AuthContinuationGate?
    private var activeSessionToken: UUID?

    struct PKCEPair: Sendable, Equatable {
        let verifier: String
        let challenge: String
    }

    nonisolated static func generatePKCEPair() -> PKCEPair {
        var randomBytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let seedData: Data
        if status == errSecSuccess {
            seedData = Data(randomBytes)
        } else {
            seedData = Data((UUID().uuidString + UUID().uuidString).utf8)
        }
        let verifier = base64URLEncode(seedData)
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(digest))
        return PKCEPair(verifier: verifier, challenge: challenge)
    }

    nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func generateStateNonce() -> String {
        var randomBytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let data = (status == errSecSuccess) ? Data(randomBytes) : Data(UUID().uuidString.utf8)
        return base64URLEncode(data)
    }

    nonisolated static func buildAuthorizationURL(
        challenge: String,
        callbackURL: String = callbackURLString,
        state: String? = nil
    ) -> URL? {
        var effectiveCallback = callbackURL
        if let state, !state.isEmpty, var cbComponents = URLComponents(string: callbackURL) {
            var items = cbComponents.queryItems ?? []
            items.append(URLQueryItem(name: "state", value: state))
            cbComponents.queryItems = items
            if let built = cbComponents.string {
                effectiveCallback = built
            }
        }
        var components = URLComponents(string: "https://openrouter.ai/auth")
        components?.queryItems = [
            URLQueryItem(name: "callback_url", value: effectiveCallback),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        return components?.url
    }

    nonisolated static func extractAuthorizationCode(
        from callbackURL: URL,
        expectedState: String? = nil
    ) -> String? {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else { return nil }
        guard components.scheme?.lowercased() == callbackScheme,
              components.host?.lowercased() == "openrouter-oauth",
              components.path.isEmpty || components.path == "/" else {
            return nil
        }
        if let expectedState, !expectedState.isEmpty {
            let returnedState = components.queryItems?.first(where: { $0.name == "state" })?.value
            guard returnedState == expectedState else { return nil }
        }
        let code = components.queryItems?.first(where: { $0.name == "code" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let code, !code.isEmpty else { return nil }
        return code
    }

    nonisolated static func parseKeyExchangeResponse(_ data: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenRouterOAuthError.invalidKeyResponse
        }
        let keyCandidate = (obj["key"] as? String)
            ?? ((obj["data"] as? [String: Any])?["key"] as? String)
        let cleaned = LLMHTTPPolicy.sanitizedAPIKey(keyCandidate ?? "")
        guard !cleaned.isEmpty else {
            throw OpenRouterOAuthError.invalidKeyResponse
        }
        return cleaned
    }

    private final class AuthContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var pendingResult: Result<URL, Error>?
        private var finished = false

        func install(_ continuation: CheckedContinuation<URL, Error>) -> Bool {
            let immediate: Result<URL, Error>? = lock.withLock {
                if finished {
                    let res = pendingResult ?? .failure(CancellationError())
                    pendingResult = nil
                    return res
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
                return false
            }
            return true
        }

        func resume(with result: Result<URL, Error>) {
            let cont = lock.withLock { () -> CheckedContinuation<URL, Error>? in
                guard !finished else { return nil }
                finished = true
                if let c = continuation {
                    continuation = nil
                    return c
                }
                pendingResult = result
                return nil
            }
            cont?.resume(with: result)
        }
    }

    private nonisolated static func makeEphemeralExchangeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: SameOriginRedirectDelegate.shared, delegateQueue: nil)
    }

    func authorize() async throws -> String {
        activeGate?.resume(with: .failure(OpenRouterOAuthError.cancelled))
        activeGate = nil
        activeSession?.cancel()
        activeSession = nil
        activeSessionToken = nil

        let pkce = Self.generatePKCEPair()
        let stateNonce = Self.generateStateNonce()
        guard let authURL = Self.buildAuthorizationURL(challenge: pkce.challenge, state: stateNonce) else {
            throw OpenRouterOAuthError.invalidKeyResponse
        }

        let gate = AuthContinuationGate()
        let sessionToken = UUID()
        activeGate = gate
        activeSessionToken = sessionToken
        let callbackURL: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                let session = ASWebAuthenticationSession(
                    url: authURL,
                    callbackURLScheme: Self.callbackScheme
                ) { [weak self] url, error in
                    Task { @MainActor in
                        if self?.activeSessionToken == sessionToken {
                            self?.activeSession = nil
                            self?.activeGate = nil
                            self?.activeSessionToken = nil
                        }
                        if let authErr = error as? ASWebAuthenticationSessionError,
                           authErr.code == .canceledLogin {
                            gate.resume(with: .failure(OpenRouterOAuthError.cancelled))
                            return
                        }
                        if let error {
                            gate.resume(with: .failure(OpenRouterOAuthError.exchangeFailed(error.localizedDescription)))
                            return
                        }
                        guard let url else {
                            gate.resume(with: .failure(OpenRouterOAuthError.missingCallbackCode))
                            return
                        }
                        gate.resume(with: .success(url))
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                self.activeSession = session
                if !session.start() {
                    if self.activeSessionToken == sessionToken {
                        self.activeSession = nil
                        self.activeGate = nil
                        self.activeSessionToken = nil
                    }
                    gate.resume(with: .failure(OpenRouterOAuthError.exchangeFailed("")))
                }
            }
        } onCancel: {
            gate.resume(with: .failure(CancellationError()))
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionToken == sessionToken else { return }
                self.activeSession?.cancel()
                self.activeSession = nil
                self.activeGate = nil
                self.activeSessionToken = nil
            }
        }

        guard let code = Self.extractAuthorizationCode(from: callbackURL, expectedState: stateNonce) else {
            throw OpenRouterOAuthError.missingCallbackCode
        }
        return try await Self.exchangeCodeForAPIKey(code: code, verifier: pkce.verifier)
    }

    nonisolated static func exchangeCodeForAPIKey(
        code: String,
        verifier: String,
        session suppliedSession: URLSession? = nil
    ) async throws -> String {
        let ephemeralSession: URLSession? = (suppliedSession == nil) ? makeEphemeralExchangeSession() : nil
        let session = suppliedSession ?? ephemeralSession!
        defer { ephemeralSession?.finishTasksAndInvalidate() }

        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/auth/keys")!)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload: [String: String] = [
            "code": code,
            "code_verifier": verifier,
            "code_challenge_method": "S256"
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await BoundedHTTPDataReader.data(
                for: req,
                session: session,
                maxBytes: 64 * 1024,
                errorMaxBytes: 64 * 1024,
                truncateErrorBody: false,
                redirectPolicy: .sameOrigin
            )
        } catch BoundedHTTPDataError.payloadTooLarge {
            throw OpenRouterOAuthError.invalidKeyResponse
        } catch BoundedHTTPDataError.nonHTTPResponse {
            throw OpenRouterOAuthError.exchangeFailed("")
        }
        guard (200...299).contains(http.statusCode) else {
            var detail = "HTTP \(http.statusCode)"
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty {
                detail = String(msg.prefix(300))
            }
            throw OpenRouterOAuthError.exchangeFailed(detail)
        }
        return try parseKeyExchangeResponse(data)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let activeWindow = scenes
            .first(where: { $0.activationState == .foregroundActive })?
            .windows
            .first(where: { $0.isKeyWindow }) {
            return activeWindow
        }
        if let anyWindow = scenes.flatMap(\.windows).first {
            return anyWindow
        }
        return ASPresentationAnchor()
    }
}
