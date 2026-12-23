import CryptoKit
import Foundation
import SwiftData
import Synchronization
import FugueCore

extension Notification.Name {
    static let iosBoxProviderAuthorizationChanged = Notification.Name("IOSBoxProviderAuthorizationChanged")
}

@Model
final class ProviderConfig {
    private static let authorizationEpochs = Mutex<[UUID: UInt64]>([:])
    @Attribute(.unique) var id: UUID
    var name: String
    var protocolRaw: String
    var baseURL: String
    var iconSymbol: String
    var accentHex: String
    var isEnabled: Bool
    var sortOrder: Int
    var modelsData: Data
    var headersData: Data
    var notes: String
    var createdAt: Date
    var updatedAt: Date
    private var restoredCredentialID: UUID?
    private var connectionCredentialID: UUID?

    @Transient private var cachedModelsSource: Data?
    @Transient private var cachedModelsDecoded: [ModelSpec]?
    @Transient private var cachedHeadersSource: Data?
    @Transient private var cachedHeadersDecoded: [CustomHeader]?

    init(
        id: UUID = UUID(),
        name: String,
        protocolType: APIProtocolType,
        baseURL: String,
        iconSymbol: String = "server.rack",
        accentHex: String = "#3F6EF6",
        isEnabled: Bool = true,
        sortOrder: Int = 0,
        models: [ModelSpec] = [],
        customHeaders: [CustomHeader] = [],
        notes: String = "",
        isRestored: Bool = false
    ) {
        let uniqueModels = Self.deduplicated(models)
        let encodedModels = Self.encodeJSON(uniqueModels)
        let encodedHeaders = Self.encodeJSON(customHeaders)
        let safeAddress = EndpointResolver.isSafeProviderAddress(baseURL) ? baseURL : ""
        self.id = id
        self.name = name
        self.protocolRaw = protocolType.rawValue
        self.baseURL = safeAddress
        self.iconSymbol = iconSymbol
        self.accentHex = accentHex
        self.isEnabled = isEnabled && (baseURL.isEmpty || !safeAddress.isEmpty)
        self.sortOrder = sortOrder
        self.modelsData = encodedModels
        self.headersData = encodedHeaders
        self.notes = notes
        self.createdAt = Date()
        self.updatedAt = Date()
        self.restoredCredentialID = isRestored ? UUID() : nil
        self.cachedModelsSource = encodedModels
        self.cachedModelsDecoded = uniqueModels
        self.cachedHeadersSource = encodedHeaders
        self.cachedHeadersDecoded = customHeaders
    }

    // Backup IDs preserve conversation references. Only a locally generated ID can
    // select a new Keychain namespace when that backup recreates a missing provider.
    var credentialID: UUID { connectionCredentialID ?? restoredCredentialID ?? id }

    private static func authorizationEpoch(for id: UUID) -> UInt64 {
        authorizationEpochs.withLock { $0[id, default: 0] }
    }

    private func invalidateTransmissionApproval() {
        let providerID = id
        Self.authorizationEpochs.withLock { $0[providerID, default: 0] &+= 1 }
        NotificationCenter.default.post(name: .iosBoxProviderAuthorizationChanged, object: nil)
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        invalidateTransmissionApproval()
        isEnabled = enabled
    }

    func setProtocolRaw(_ value: String) {
        guard protocolRaw != value else { return }
        invalidateTransmissionApproval()
        protocolRaw = value
    }

    /// Call only for an explicitly committed address. Retire the old namespace after the
    /// database has committed the new destination so a failed save preserves the account.
    func updateConnectionAddress(_ address: String, store: any CredentialsStore = KeychainService.shared) throws {
        guard !usesChatGPTPlan || address == ChatGPTPlan.resource else { throw LLMError.unavailableModel }
        try EndpointResolver.requireSafeProviderAddress(address)
        guard baseURL != address else { return }
        invalidateTransmissionApproval()
        let previousAddress = baseURL
        let previousID = credentialID
        let previousOverride = connectionCredentialID
        let previousHeaders = customHeaders
        let changingOrigin = !ProviderSetupDraft.sameOrigin(previousAddress, address)
        if changingOrigin {
            connectionCredentialID = UUID()
            customHeaders = []
        }
        baseURL = address
        do {
            try modelContext?.save()
        } catch {
            baseURL = previousAddress
            connectionCredentialID = previousOverride
            customHeaders = previousHeaders
            throw error
        }
        if changingOrigin {
            store.deleteAPIKey(for: previousID)
            Self.deleteHeaderSecrets(previousHeaders.filter(\.isSecret).map(\.id), credentialID: previousID, in: store)
        }
    }

    var isRestoredFromBackup: Bool { restoredCredentialID != nil }

    var usesChatGPTPlan: Bool { protocolRaw == ChatGPTPlan.protocolMarker }

    var planToken: (@Sendable (_ rejectedToken: String?) async throws -> String)? {
        guard usesChatGPTPlan else { return nil }
        let id = credentialID
        return { rejected in try await ChatGPTPlanTokens.shared.accessToken(for: id, rejecting: rejected) }
    }

    var apiKey: String { apiKey(in: KeychainService.shared) }

    func apiKey(in store: any CredentialsStore) -> String {
        if usesChatGPTPlan { return "" }
        let key = store.loadAPIKey(for: credentialID)
        return matchesIssuer(key) ? key : ""
    }

    var protocolType: APIProtocolType {
        get { usesChatGPTPlan ? .openAIResponses : APIProtocolType(rawValue: protocolRaw) ?? .openAICompatible }
        set {
            setProtocolRaw(newValue.rawValue)
            updatedAt = Date()
        }
    }

    /// Always unique by `id`: duplicates (from older data or remote lists) would crash
    /// `Dictionary(uniqueKeysWithValues:)` and confuse `ForEach` identity.
    var models: [ModelSpec] {
        get {
            guard !modelsData.isEmpty else { return [] }
            if let cached = cachedModelsDecoded, cachedModelsSource == modelsData {
                return cached
            }
            let decoded = Self.deduplicated(Self.decodeJSON(ModelSpec.self, from: modelsData))
            cachedModelsSource = modelsData
            cachedModelsDecoded = decoded
            return decoded
        }
        set {
            let unique = Self.deduplicated(newValue)
            let encoded = Self.encodeJSON(unique)
            if modelsData != encoded { invalidateTransmissionApproval() }
            modelsData = encoded
            cachedModelsSource = encoded
            cachedModelsDecoded = unique
            updatedAt = Date()
        }
    }

    /// Keeps the first occurrence of each model ID, preserving order.
    static func deduplicated(_ specs: [ModelSpec]) -> [ModelSpec] {
        var seen = Set<String>()
        return specs.filter { seen.insert($0.id).inserted }
    }

    var hasAuthentication: Bool { hasAuthentication(in: KeychainService.shared) }

    func hasAuthentication(in store: any CredentialsStore) -> Bool {
        if usesChatGPTPlan {
            guard ChatGPTPlan.isEnabled, baseURL == ChatGPTPlan.resource, let saved = ChatGPTPlanSession.load(credentialID, store: store) else { return false }
            return !saved.refreshToken.isEmpty && saved.scopes.contains(ChatGPTPlan.scope)
        }
        return store.hasAPIKey(for: credentialID) || resolvedCustomHeaders(in: store).contains {
            $0.isEnabled && CustomHeader.looksSensitive($0.key) && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var hasConfiguredChatAPI: Bool {
        guard !isDeleted, isEnabled,
              let url = try? EndpointResolver.chatEndpoint(baseURL: baseURL, protocolType: protocolType),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.lowercased() != "api.example.com",
              !NetworkLocation.isInsecureModelServiceURL(baseURL) else { return false }
        if usesChatGPTPlan { return hasAuthentication }
        return NetworkLocation.isLocalOrPrivate(baseURL: baseURL) || hasAuthentication
    }

    var isReadyForChat: Bool { hasConfiguredChatAPI && !enabledModels.isEmpty }

    static func readyTargets(in providers: [ProviderConfig]) -> [ResolvedModelTarget] {
        providers.filter(\.hasConfiguredChatAPI).flatMap { provider in provider.enabledModels.map { provider.makeTarget(for: $0) } }
    }

    var enabledModels: [ModelSpec] { models.filter(\.isSelectable) }

    @MainActor
    func credentialRevisionCheck() -> @MainActor @Sendable () -> Bool {
        let account = credentialID
        let secretAccounts = [account.uuidString, KeychainService.extraKeysAccount(providerID: account)]
            + customHeaders.filter(\.isSecret).map { headerAccount(for: $0.id) }
        let secretRevisions = secretAccounts.map { KeychainService.shared.secretRevision(account: $0) }
        return { secretAccounts.map({ KeychainService.shared.secretRevision(account: $0) }) == secretRevisions }
    }

    @MainActor
    func transmissionCheck(for modelID: String? = nil) -> @MainActor @Sendable () throws -> Void {
        let address = baseURL
        let protocolName = protocolRaw
        let account = credentialID
        let keys = allAPIKeys
        let headers = resolvedCustomHeaders
        let revisionsCurrent = credentialRevisionCheck()
        let providerID = id
        let authorizationEpoch = Self.authorizationEpoch(for: providerID)
        let planIdentity = usesChatGPTPlan ? ChatGPTPlanSession.load(account)?.authorizationIdentity : nil
        return { [weak self] in
            guard let self, self.modelContext != nil, !self.isDeleted, self.isEnabled,
                  self.baseURL == address, self.protocolRaw == protocolName,
                  (!self.usesChatGPTPlan || (self.hasAuthentication && planIdentity != nil
                      && ChatGPTPlanSession.load(account)?.authorizationIdentity == planIdentity)),
                  self.credentialID == account, self.allAPIKeys == keys, self.resolvedCustomHeaders == headers,
                  Self.authorizationEpoch(for: providerID) == authorizationEpoch,
                  revisionsCurrent(),
                  (modelID == nil || self.enabledModels.contains(where: { $0.id == modelID })) else {
                throw LLMError.unavailableModel
            }
            try EndpointResolver.requireSafeProviderAddress(address)
        }
    }

    var customHeaders: [CustomHeader] {
        get {
            guard !headersData.isEmpty else { return [] }
            if let cached = cachedHeadersDecoded, cachedHeadersSource == headersData {
                return cached
            }
            let decoded = Self.decodeJSON(CustomHeader.self, from: headersData)
            cachedHeadersSource = headersData
            cachedHeadersDecoded = decoded
            return decoded
        }
        set {
            let encoded = Self.encodeJSON(newValue)
            if headersData != encoded { invalidateTransmissionApproval() }
            headersData = encoded
            cachedHeadersSource = encoded
            cachedHeadersDecoded = newValue
            updatedAt = Date()
        }
    }

    /// Headers ready to send: secret values are loaded from the given credentials store.
    var resolvedCustomHeaders: [CustomHeader] { resolvedCustomHeaders(in: KeychainService.shared) }

    func resolvedCustomHeaders(in store: any CredentialsStore) -> [CustomHeader] {
        customHeaders.map { header in
            guard header.isSecret else { return header }
            var resolved = header
            resolved.value = store.loadSecret(account: headerAccount(for: header.id))
            return resolved
        }
    }

    /// Adds a header; secret values go to the Keychain and are never written to the database.
    @discardableResult
    func addCustomHeader(key: String, value: String, isSecret: Bool, save: (String, String) -> Bool = { KeychainService.shared.saveSecret($0, account: $1) }) -> Bool {
        var header = CustomHeader(key: key, value: value, isSecret: isSecret)
        if isSecret {
            guard save(value, headerAccount(for: header.id)) else { return false }
            header.value = ""
        }
        customHeaders = customHeaders + [header]
        return true
    }

    func removeCustomHeader(id headerID: UUID, commit: () throws -> Void) rethrows {
        let previous = customHeaders
        guard let header = previous.first(where: { $0.id == headerID }) else { return }
        let account = headerAccount(for: headerID)
        let timestamp = updatedAt
        customHeaders = previous.filter { $0.id != headerID }
        do { try commit() }
        catch {
            customHeaders = previous
            updatedAt = timestamp
            throw error
        }
        if header.isSecret { KeychainService.shared.deleteSecret(account: account) }
    }

    /// Removes every Keychain item owned by this provider (API keys + secret headers) and connection overrides.
    func deleteAllSecrets(
        in store: any CredentialsStore = KeychainService.shared,
        connectionSettings: ProviderConnectionSettingsStore = .shared
    ) {
        Self.deleteSecrets(providerID: id, credentialID: credentialID,
                           secretHeaderIDs: customHeaders.filter(\.isSecret).map(\.id),
                           in: store, connectionSettings: connectionSettings)
    }

    static func deleteSecrets(
        providerID: UUID, credentialID: UUID, secretHeaderIDs: [UUID],
        in store: any CredentialsStore = KeychainService.shared,
        connectionSettings: ProviderConnectionSettingsStore = .shared
    ) {
        store.deleteSecret(account: ChatGPTPlanSession.account(credentialID))
        store.deleteAPIKey(for: credentialID)
        deleteHeaderSecrets(secretHeaderIDs, credentialID: credentialID, in: store)
        connectionSettings.remove(for: providerID)
    }

    var extraAPIKeys: [String] { KeychainService.shared.loadExtraAPIKeys(for: credentialID).filter(matchesIssuer) }

    var allAPIKeys: [String] { KeychainService.shared.loadAllAPIKeys(for: credentialID).filter(matchesIssuer) }

    /// 0 means automatic (45s standard / 120s reasoning & LAN); > 0 overrides stream idle timeout in seconds.
    var idleTimeoutSeconds: Int {
        get { ProviderConnectionSettingsStore.shared.idleTimeoutSeconds(for: id) }
        set {
            ProviderConnectionSettingsStore.shared.setIdleTimeoutSeconds(newValue, for: id)
            updatedAt = Date()
        }
    }

    var customIdleTimeout: TimeInterval? { idleTimeoutSeconds > 0 ? TimeInterval(idleTimeoutSeconds) : nil }

    /// One-time hardening for data saved before secret headers existed: credentials stored
    /// in plaintext headers (e.g. `Authorization`) are moved into the Keychain.
    /// Returns true if anything changed.
    @discardableResult
    func moveSensitiveHeadersToKeychain() -> Bool {
        var changed = false
        let updated = customHeaders.map { header -> CustomHeader in
            guard !header.isSecret, !header.value.isEmpty, CustomHeader.looksSensitive(header.key),
                  KeychainService.shared.saveSecret(header.value, account: headerAccount(for: header.id)) else {
                return header // keep plaintext rather than lose the credential
            }
            var secured = header
            secured.isSecret = true
            secured.value = ""
            changed = true
            return secured
        }
        if changed {
            customHeaders = updated
        }
        return changed
    }

    private func headerAccount(for headerID: UUID) -> String {
        KeychainService.headerAccount(providerID: credentialID, headerID: headerID)
    }

    func matchesIssuer(_ key: String) -> Bool {
        ProviderTemplate.mismatchedIssuer(apiKey: key, baseURL: baseURL) == nil
    }

    private static func deleteHeaderSecrets(_ headerIDs: [UUID], credentialID: UUID, in store: any CredentialsStore) {
        for headerID in headerIDs {
            store.deleteSecret(account: KeychainService.headerAccount(providerID: credentialID, headerID: headerID))
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) -> [T] {
        (try? JSONDecoder().decode([T].self, from: data)) ?? []
    }

    func makeTarget(for spec: ModelSpec) -> ResolvedModelTarget {
        ResolvedModelTarget(
            providerID: id,
            providerName: name,
            protocolType: protocolType,
            modelID: spec.id,
            modelDisplayName: spec.displayName,
            accentHex: accentHex,
            supportsVision: spec.supportsVision,
            supportsReasoning: spec.supportsReasoning
        )
    }
}

