import Foundation
import Network
import Security
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FugueLLM

@MainActor
final class ChatGPTConnectionTests: XCTestCase {
    func testIdleLoopbackConnectionExpiresAndNormalCallbackStillWorks() async throws {
        let flow = ChatGPTAuthorization(connectionReadTimeout: .milliseconds(150))
        let (callback, _) = try await flow.authorizeInBrowser(previous: nil) { url in
            let fields = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                .compactMap { item in item.value.map { (item.name, $0) } })
            var target = URLComponents(string: fields["redirect_uri"]!)!
            let idle = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(target.port!))!, using: .tcp)
            idle.start(queue: .main)
            Task { @MainActor in
                defer { idle.cancel() }
                for _ in 0..<20 where flow.activeConnectionCount == 0 { try? await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(flow.activeConnectionCount, 1)
                for _ in 0..<200 where flow.activeConnectionCount != 0 { try? await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(flow.activeConnectionCount, 0)
                target.queryItems = [URLQueryItem(name: "state", value: fields["state"]),
                                     URLQueryItem(name: "code", value: "device-test"),
                                     URLQueryItem(name: "client_id", value: "oaiapp_local")]
                _ = try? await URLSession.shared.data(for: URLRequest(url: target.url!))
            }
        }
        XCTAssertEqual(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.last?.value, "oaiapp_local")
    }

    func testNewCallbackCanReplaceAnIdleConnection() async throws {
        let flow = ChatGPTAuthorization(connectionReadTimeout: .seconds(5), maximumConnectionCount: 1)
        let (callback, _) = try await flow.authorizeInBrowser(previous: nil) { url in
            let fields = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                .compactMap { item in item.value.map { (item.name, $0) } })
            var target = URLComponents(string: fields["redirect_uri"]!)!
            let idle = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(target.port!))!, using: .tcp)
            idle.start(queue: .main)
            Task { @MainActor in
                defer { idle.cancel() }
                for _ in 0..<20 where flow.activeConnectionCount == 0 { try? await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(flow.activeConnectionCount, 1)
                target.queryItems = [URLQueryItem(name: "state", value: fields["state"]),
                                     URLQueryItem(name: "code", value: "device-test"),
                                     URLQueryItem(name: "client_id", value: "oaiapp_local")]
                _ = try? await URLSession.shared.data(for: URLRequest(url: target.url!))
            }
        }
        XCTAssertEqual(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.last?.value, "oaiapp_local")
    }

    func testReconnectCannotOverwriteLaterDisconnect() throws {
        let id = UUID()
        defer { KeychainService.shared.deleteSecret(account: ChatGPTPlanSession.account(id)) }
        let initial = ChatGPTPlanSession(clientID: "oaiapp_test", subject: "subject", email: nil,
                                         idToken: "identity", accessToken: "access", refreshToken: "refresh",
                                         expiresAt: .distantFuture, scopes: [ChatGPTPlan.scope])
        try initial.save(id)
        try ChatGPTPlanSession.requireUnchanged(initial, id: id)
        var refreshed = initial
        refreshed.accessToken = "rotated"
        refreshed.refreshToken = "rotated-refresh"
        try refreshed.save(id)
        try ChatGPTPlanSession.requireUnchanged(initial, id: id)
        let signedOut = initial.signedOut()
        try signedOut.save(id)
        XCTAssertThrowsError(try ChatGPTPlanSession.requireUnchanged(initial, id: id))
        XCTAssertEqual(ChatGPTPlanSession.load(id), signedOut)
    }

    func testPendingProviderAuthorizationSurvivesRefreshButNotReconnect() throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let provider = ProviderConfig(name: "ChatGPT", protocolType: .openAIResponses, baseURL: ChatGPTPlan.resource,
                                      models: [ModelSpec(id: "visible")])
        provider.protocolRaw = ChatGPTPlan.protocolMarker
        container.mainContext.insert(provider)
        try container.mainContext.save()
        let id = provider.credentialID
        defer { provider.deleteAllSecrets() }
        let initial = ChatGPTPlanSession(clientID: "oaiapp_test", subject: "subject", email: nil, idToken: "id",
                                         accessToken: "access", refreshToken: "refresh", expiresAt: .distantFuture,
                                         scopes: [ChatGPTPlan.scope], authorizationRevision: UUID())
        try initial.save(id)
        let check = provider.transmissionCheck(for: "visible")
        let identity = AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider)
        XCTAssertNoThrow(try check())
        var refreshed = initial
        refreshed.accessToken = "new-access"; refreshed.refreshToken = "new-refresh"
        try refreshed.save(id)
        XCTAssertNoThrow(try check())
        XCTAssertEqual(identity, AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider))
        var reconnected = refreshed
        reconnected.authorizationRevision = UUID()
        try reconnected.save(id)
        XCTAssertThrowsError(try check())
        XCTAssertNotEqual(identity, AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider))
    }

    func testNewAndReturningRegistrationMustMatchThePendingAttempt() throws {
        let redirect = URL(string: "http://127.0.0.1:34567/auth/callback")!
        func grant(_ query: String, previous: String? = nil, base: URL? = nil) throws -> (String, String) {
            let url = URL(string: (base ?? redirect).absoluteString + "?" + query)!
            return try ChatGPTAuthorization.grant(callback: url, redirect: redirect, state: "pending", previousID: previous)
        }
        XCTAssertEqual(try grant("state=pending&code=ok&client_id=oaiapp_one").1, "oaiapp_one")
        XCTAssertEqual(try grant("state=pending&code=ok", previous: "oaiapp_one").0, "ok")
        for query in ["state=wrong&code=ok", "state=pending&error=access_denied&code=ok",
                      "state=pending&state=pending&code=ok", "state=pending&code=ok&client_id=oaiapp_other",
                      "state=pending&code=ok&client_id=oaiapp_one&client_id=oaiapp_one"] {
            XCTAssertThrowsError(try grant(query, previous: "oaiapp_one"))
        }
        XCTAssertThrowsError(try grant("state=pending&code=ok"))
        XCTAssertThrowsError(try grant("state=pending&code=ok&client_id=dynamic_agent_client"))
        XCTAssertThrowsError(try grant("state=pending&code=ok", previous: "oaiapp_one", base: URL(string: "http://127.0.0.1:34568/auth/callback")))
    }

    func testDeviceLoopbackReceivesBrowserCallbackWithMatchingPKCEAndDynamicRegistration() async throws {
        let flow = ChatGPTAuthorization()
        let (callback, redirect) = try await flow.authorizeInBrowser(previous: nil) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let fields = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
            XCTAssertEqual(url.host, "auth.openai.com")
            XCTAssertEqual(fields["client_id"], "dynamic_agent_client")
            XCTAssertEqual(fields["code_challenge_method"], "S256")
            XCTAssertEqual(fields["code_challenge"]?.count, 43)
            XCTAssertTrue(fields["scope"]!.contains(ChatGPTPlan.scope))
            XCTAssertTrue(fields["ext_agent_host_id"]!.hasPrefix("urn:uuid:"))
            var target = URLComponents(string: fields["redirect_uri"]!)!
            XCTAssertEqual(target.host, "127.0.0.1")
            XCTAssertEqual(target.path, "/auth/callback")
            target.queryItems = [URLQueryItem(name: "state", value: fields["state"]),
                                 URLQueryItem(name: "code", value: "device-test"),
                                 URLQueryItem(name: "client_id", value: "oaiapp_local")]
            let request = URLRequest(url: target.url!)
            Task { _ = try? await URLSession.shared.data(for: request) }
        }
        XCTAssertEqual(redirect.host, "127.0.0.1")
        XCTAssertEqual(callback.port, redirect.port)
        XCTAssertEqual(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.last?.value, "oaiapp_local")
    }

    func testCallbackReceiptIsStaticPrivateUTF8HTML() throws {
        let response = String(decoding: ChatGPTAuthorization.callbackReceipt(), as: UTF8.self)
        let parts = response.components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(parts.count, 2)
        let header = try XCTUnwrap(parts.first)
        let html = try XCTUnwrap(parts.dropFirst().first)
        XCTAssertTrue(header.contains("Content-Type: text/html; charset=utf-8"))
        XCTAssertTrue(header.contains("Content-Length: \(html.utf8.count)\r\n"))
        XCTAssertTrue(header.contains("Cache-Control: no-store"))
        XCTAssertTrue(header.contains("Referrer-Policy: no-referrer"))
        XCTAssertTrue(header.contains("default-src 'none'"))
        XCTAssertTrue(html.contains("<main><p>"))
        XCTAssertFalse(html.contains("http"))
    }

    func testCatalogUsesAccountSlugsAndOnlyVisibleModels() throws {
        let data = Data(#"{"models":[{"slug":"visible","display_name":"Preferred","visibility":"list"},{"slug":"hidden","visibility":"hide"},{"slug":"visible","visibility":"list"},{"slug":"second","visibility":"list"}]}"#.utf8)
        let models = try ChatGPTPlan.parseModels(data)
        XCTAssertEqual(models.map(\.id), ["visible", "second"])
        XCTAssertEqual(models.map(\.displayName), ["Preferred", "second"])
        XCTAssertThrowsError(try ChatGPTPlan.parseModels(Data(#"{"models":[]}"#.utf8)))
    }

    func testJWTRequiresSignatureAudienceExpirationAndNonce() throws {
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        // PKCS#1 DER sequence containing a 2048-bit positive integer and public exponent 65537.
        let modulus = der.dropFirst(9).prefix(256)
        let encode = ChatGPTWebAuthentication.base64URLEncode
        let jwks = try JSONSerialization.data(withJSONObject: ["keys": [["kty":"RSA", "kid":"test", "n": encode(Data(modulus)), "e":"AQAB"]]])
        let header = encode(Data(#"{"alg":"RS256","kid":"test"}"#.utf8))
        let claims = encode(Data(#"{"iss":"https://auth.openai.com","sub":"subject","iat":1000,"exp":2000,"aud":"oaiapp_A","nonce":"n"}"#.utf8))
        let message = header + "." + claims
        let signature = try XCTUnwrap(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(message.utf8) as CFData, nil) as Data?)
        let jwt = message + "." + encode(signature)
        func verify(_ jwt: String, _ client: String = "oaiapp_A", _ nonce: String = "n", _ time: Double = 1500) throws -> String {
            try ChatGPTIdentity.verify(jwt, clientID: client, nonce: nonce, keys: jwks, now: Date(timeIntervalSince1970: time)).sub
        }
        XCTAssertEqual(try verify(jwt), "subject")
        XCTAssertThrowsError(try verify(jwt, "oaiapp_B"))
        XCTAssertThrowsError(try verify(jwt, "oaiapp_A", "other"))
        XCTAssertThrowsError(try verify(jwt, "oaiapp_A", "n", 2001))
        XCTAssertThrowsError(try verify(message + "." + encode(Data(repeating: 0, count: signature.count))))
    }

    func testPlanBuildFlagDefaultsToDisabledForMissingOrUnexpandedValues() {
        XCTAssertTrue(ChatGPTPlan.enablesPlan("YES"))
        for value: Any? in [nil, "NO", "", "$(IOSBOX_CHATGPT_PLAN_ENABLED)", true] {
            XCTAssertFalse(ChatGPTPlan.enablesPlan(value))
        }
    }

    func testRejectedTokenThatMatchesTheFirstRefreshOutputIsNeverReturned() async throws {
        let id = UUID()
        defer { KeychainService.shared.deleteSecret(account: ChatGPTPlanSession.account(id)) }
        let initial = ChatGPTPlanSession(clientID: "oaiapp_fixture", subject: "fixture", email: nil,
                                         idToken: "fixture", accessToken: "old", refreshToken: "first",
                                         expiresAt: .distantPast, scopes: [ChatGPTPlan.scope])
        try initial.save(id)
        let manager = ChatGPTPlanTokens { saved in
            switch saved.refreshToken {
            case "first":
                return ChatGPTPlan.Tokens(access_token: "rejected", refresh_token: "second",
                                          id_token: nil, expires_in: 3600, scope: nil, token_type: "bearer")
            case "second":
                return ChatGPTPlan.Tokens(access_token: "usable", refresh_token: "third",
                                          id_token: nil, expires_in: 3600, scope: nil, token_type: "bearer")
            default:
                XCTFail("Unexpected third refresh")
                throw ChatGPTPlanError.expired
            }
        }
        let value = try await manager.accessToken(for: id, rejecting: "rejected")
        XCTAssertEqual(value, "usable")
        XCTAssertEqual(ChatGPTPlanSession.load(id)?.refreshToken, "third")
    }

    func testCancelingOneWaiterDoesNotDiscardRotatingRefreshForOtherCaller() async throws {
        actor RefreshGate {
            var open = false
            var continuation: CheckedContinuation<Void, Never>?
            func wait() async {
                if open { return }
                await withCheckedContinuation { continuation = $0 }
            }
            func release() {
                open = true
                continuation?.resume()
                continuation = nil
            }
        }
        let id = UUID()
        defer { KeychainService.shared.deleteSecret(account: ChatGPTPlanSession.account(id)) }
        let initial = ChatGPTPlanSession(clientID: "oaiapp_fixture", subject: "fixture", email: nil,
                                         idToken: "fixture", accessToken: "old", refreshToken: "before",
                                         expiresAt: .distantPast, scopes: [ChatGPTPlan.scope])
        try initial.save(id)
        let started = expectation(description: "Synthetic refresh started")
        let canceled = expectation(description: "Waiter canceled before response")
        let gate = RefreshGate()
        let manager = ChatGPTPlanTokens { _ in
            started.fulfill()
            await gate.wait()
            return ChatGPTPlan.Tokens(access_token: "replacement", refresh_token: "after",
                                      id_token: nil, expires_in: 3600, scope: nil, token_type: "bearer")
        }
        let first = Task {
            do { _ = try await manager.accessToken(for: id); XCTFail("Canceled waiter received a token") }
            catch is CancellationError { canceled.fulfill() }
            catch { XCTFail("Expected cancellation, got " + error.localizedDescription) }
        }
        await fulfillment(of: [started], timeout: 2)
        let other = Task { try await manager.accessToken(for: id) }
        first.cancel()
        await fulfillment(of: [canceled], timeout: 2)
        await gate.release()
        await first.value
        let value = try await other.value
        XCTAssertEqual(value, "replacement")
        XCTAssertEqual(ChatGPTPlanSession.load(id)?.refreshToken, "after")
    }

    func testConcurrentRefreshesRotateOnceAndARevokedGrantStaysDisconnected() async throws {
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let id = UUID()
        defer { KeychainService.shared.deleteSecret(account: ChatGPTPlanSession.account(id)) }
        let initial = ChatGPTPlanSession(clientID: "oaiapp_renew", subject: "alice", email: nil, idToken: "identity",
                                         accessToken: "old", refreshToken: "old-refresh", expiresAt: .distantPast, scopes: [ChatGPTPlan.scope])
        try initial.save(id)
        let counter = Counter()
        let manager = ChatGPTPlanTokens { saved in
            await counter.increment()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(saved.refreshToken, "old-refresh")
            return ChatGPTPlan.Tokens(access_token: "new", refresh_token: "rotated", id_token: nil, expires_in: 3600,
                                      scope: nil, token_type: "bearer")
        }
        async let first = manager.accessToken(for: id)
        async let second = manager.accessToken(for: id)
        let results = try await [first, second]
        XCTAssertEqual(results, ["new", "new"])
        let count = await counter.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(ChatGPTPlanSession.load(id)?.refreshToken, "rotated")
        try initial.save(id)
        let revoked = ChatGPTPlanTokens { _ in throw ChatGPTPlanError.expired }
        do { _ = try await revoked.accessToken(for: id); XCTFail("Revoked token accepted") }
        catch ChatGPTPlanError.expired { }
        let signedOut = try XCTUnwrap(ChatGPTPlanSession.load(id))
        XCTAssertTrue(signedOut.accessToken.isEmpty && signedOut.refreshToken.isEmpty && signedOut.scopes.isEmpty)
        XCTAssertNotEqual(signedOut.authorizationRevision, initial.authorizationRevision)
    }

    func testPlanCredentialsStayOutOfKeyAndShareExportsAndAreDeletedWithAccount() async throws {
        let provider = ProviderConfig(name: "ChatGPT", protocolType: .openAIResponses, baseURL: ChatGPTPlan.resource,
                                      models: [ModelSpec(id: "visible")])
        provider.protocolRaw = ChatGPTPlan.protocolMarker
        let id = provider.credentialID
        defer { provider.deleteAllSecrets() }
        let session = ChatGPTPlanSession(clientID: "oaiapp_test", subject: "subject", email: nil, idToken: "id",
                                         accessToken: "access", refreshToken: "refresh", expiresAt: .distantFuture, scopes: [ChatGPTPlan.scope])
        try session.save(id)
        XCTAssertTrue(provider.hasAuthentication)
        XCTAssertTrue(provider.apiKey.isEmpty)
        XCTAssertTrue(provider.allAPIKeys.isEmpty)
        XCTAssertTrue(SystemIntegration.connection(provider).apiKey.isEmpty)
        XCTAssertFalse(VerifiedProviderConnection.matches(provider, draft: ProviderSetupDraft()))
        XCTAssertThrowsError(try provider.updateConnectionAddress("https://example.org/v1"))
        let token = try await XCTUnwrap(provider.planToken)(nil)
        XCTAssertEqual(token, "access")
        provider.deleteAllSecrets()
        XCTAssertNil(ChatGPTPlanSession.load(id))
        XCTAssertFalse(provider.hasAuthentication)
    }
}
