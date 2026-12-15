import Foundation
import FugueCore
import FugueLLM

/// Service-layer boundary encapsulating Keychain credential operations so SwiftUI views
/// never touch `KeychainService.shared` directly.
enum ProviderCredentialStore {
    @discardableResult
    static func saveAPIKey(_ apiKey: String, for credentialID: UUID) -> Bool {
        KeychainService.shared.saveAPIKey(apiKey, for: credentialID)
    }

    static func deleteAPIKey(for credentialID: UUID) {
        KeychainService.shared.deleteAPIKey(for: credentialID)
    }

    @discardableResult
    static func saveExtraAPIKeys(_ keys: [String], for credentialID: UUID) -> Bool {
        KeychainService.shared.saveExtraAPIKeys(keys, for: credentialID)
    }

    static func loadHeaderSecret(providerID: UUID, headerID: UUID) -> String {
        let account = KeychainService.headerAccount(providerID: providerID, headerID: headerID)
        return KeychainService.shared.loadSecret(account: account)
    }

    @discardableResult
    static func saveHeaderSecret(_ secret: String, providerID: UUID, headerID: UUID) -> Bool {
        let account = KeychainService.headerAccount(providerID: providerID, headerID: headerID)
        return KeychainService.shared.saveSecret(secret, account: account)
    }

    static func deleteHeaderSecret(providerID: UUID, headerID: UUID) {
        let account = KeychainService.headerAccount(providerID: providerID, headerID: headerID)
        KeychainService.shared.deleteSecret(account: account)
    }

    static func deleteChatGPTSession(for credentialID: UUID) {
        KeychainService.shared.deleteSecret(account: ChatGPTPlanSession.account(credentialID))
    }

    static func loadWebDAVBoundConfiguration(passwordAccount: String) -> String {
        KeychainService.shared.loadSecret(account: passwordAccount + "/configuration")
    }

    @discardableResult
    static func saveWebDAVBoundConfiguration(_ value: String, passwordAccount: String) -> Bool {
        KeychainService.shared.saveSecret(value, account: passwordAccount + "/configuration")
    }

    static func loadWebDAVSecret(account: String) -> String {
        KeychainService.shared.loadSecret(account: account)
    }

    static func deleteWebDAVLegacySecrets(passwordAccount: String, passphraseAccount: String) {
        KeychainService.shared.deleteSecret(account: passwordAccount)
        KeychainService.shared.deleteSecret(account: passphraseAccount)
    }

    static func loadSearchSecret(account: String) -> String {
        KeychainService.shared.loadSecret(account: account)
    }

    @discardableResult
    static func saveSearchSecret(_ rawDraftKey: String, account: String) -> Bool {
        KeychainService.shared.saveRevocableSecret(rawDraftKey, account: account)
    }
}

/// Service-layer boundary encapsulating provider connectivity probes and model discovery
/// so SwiftUI views never call `LLMTransportRuntime.shared` directly.
enum ProviderConnectivityService {
    static func pingModel(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        modelID: String,
        supportsReasoning: Bool = false,
        idleTimeoutSeconds: TimeInterval? = nil,
        chatGPTPlanToken: (@Sendable (_ rejectedToken: String?) async throws -> String)? = nil,
        validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> LLMPingResult {
        try await LLMTransportRuntime.shared.pingModel(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            modelID: modelID,
            supportsReasoning: supportsReasoning,
            idleTimeoutSeconds: idleTimeoutSeconds,
            chatGPTPlanToken: chatGPTPlanToken,
            validateBeforeSending: validateBeforeSending
        )
    }

    static func fetchModels(
        providerName: String,
        protocolType: APIProtocolType,
        baseURL: String,
        apiKey: String,
        apiKeys: [String] = [],
        customHeaders: [CustomHeader],
        validateBeforeSending: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> [ModelSpec] {
        try await LLMTransportRuntime.shared.fetchModels(
            providerName: providerName,
            protocolType: protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: apiKeys,
            customHeaders: customHeaders,
            validateBeforeSending: validateBeforeSending
        )
    }
}
