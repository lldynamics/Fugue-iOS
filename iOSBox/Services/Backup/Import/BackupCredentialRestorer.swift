import Foundation
import FugueCore
import SwiftData

/// Restores provider credentials, search/MCP/S3 secrets, pending provider activations, and
/// conflicting unsent drafts from a decrypted backup payload after archive merge completes.
@MainActor
enum BackupCredentialRestorer {
    static func validDestination(_ raw: String) -> Bool {
        EndpointResolver.isSafeProviderAddress(raw)
    }

    /// The preview also covers a provider that the archive will create during this restore.
    static func credentialMatch(
        _ bundle: BackupProviderSecretBundle,
        source: ProviderBackup?,
        local: ProviderConfig?
    ) -> BackupCredentialMatch {
        let raw = bundle.rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraCount = Set((bundle.extraAPIKeys ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }).count
        let headers = bundle.secretHeaders.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let count = (bundle.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1) + extraCount + headers.count
        guard let source else { return BackupCredentialMatch(totalCount: count, skippedCount: count, destinationMatches: false) }
        let sourceURL = source.baseURL.isEmpty ? raw : source.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let localURL = local?.baseURL.trimmingCharacters(in: .whitespacesAndNewlines) ?? sourceURL
        guard APIProtocolType(rawValue: source.protocolRaw) != nil, (local?.protocolRaw ?? source.protocolRaw) == source.protocolRaw,
              validDestination(raw), sourceURL == raw, localURL == raw else {
            return BackupCredentialMatch(totalCount: count, skippedCount: count, destinationMatches: false)
        }
        let localHeaders = local?.customHeaders ?? source.customHeaders
        var match = BackupCredentialMatch(totalCount: count, skippedCount: 0, destinationMatches: true)
        for key in headers.keys {
            guard let id = UUID(uuidString: key),
                  let original = source.customHeaders.first(where: { $0.id == id && $0.isSecret }),
                  localHeaders.contains(where: { $0.id == id && $0.isSecret && $0.key.caseInsensitiveCompare(original.key) == .orderedSame }) else {
                match.skippedCount += 1
                continue
            }
            match.headerIDs[key] = id
        }
        return match
    }

    static func draftRecoveryTarget(
        for draft: ChatDraft,
        id: UUID,
        store: ChatDraftStore,
        in context: ModelContext
    ) throws -> BackupDraftRecoveryTarget {
        let local = try store.draftForRecovery(id)
        if local == draft { return .unchanged }
        let recoveredID = try draft.recoveryConversationID(for: id)
        let query = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == recoveredID })
        guard let existing = try context.fetch(query).first else {
            return local.isEmpty ? .original : .separate(recoveredID, needsConversation: true)
        }
        if !existing.messages.isEmpty { return .previouslyRecovered }
        let recoveredDraft = try store.draftForRecovery(recoveredID)
        return recoveredDraft.isEmpty ? .separate(recoveredID, needsConversation: false) : .previouslyRecovered
    }

    static func applySecretsAndDrafts(
        payload: EncryptedBackupFullPayload,
        archive: BackupArchive,
        preExistingProviders: [UUID: Date],
        summary: inout ImportSummary,
        to context: ModelContext,
        tombstonePolicy: SyncTombstonePolicy,
        draftStore: ChatDraftStore?,
        profileScope: String,
        restoreSecret: (String, String) -> Bool
    ) throws {
        let archived = Dictionary(uniqueKeysWithValues: archive.providers.map { ($0.id, $0) })
        let local = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<ProviderConfig>()).map { ($0.id, $0) })
        var mutatedProviders = false

        @discardableResult
        func restore(_ value: String, account: String) -> Bool {
            guard !value.isEmpty else { return true }
            if restoreSecret(value, account) {
                summary.confirmedCredentials += 1
                return true
            } else {
                summary.failedCredentialWrites += 1
                return false
            }
        }

        for bundle in payload.providerSecrets {
            let id = bundle.providerID
            if case .enforce(let tombstoneStore) = tombstonePolicy,
               tombstoneStore.latestDeletion(kind: .provider, id: id) != nil {
                continue
            }
            let match = credentialMatch(bundle, source: archived[id], local: local[id])
            if match.skippedCount > 0 {
                summary.credentialConflicts.append(local[id]?.name ?? archived[id]?.name ?? id.uuidString)
            }
            guard match.destinationMatches, let provider = local[id] else { continue }

            let activation: PendingProviderActivation?
            if case .enforce = tombstonePolicy,
               let pending = try PendingProviderActivation.find(id, in: context), pending.profileScope == profileScope {
                let unchanged = pending.credentialID == provider.credentialID
                    && pending.providerUpdatedAt == (preExistingProviders[id] ?? provider.updatedAt)
                if unchanged && bundle.isEnabled && archived[id]?.isEnabled == true {
                    activation = pending
                    if pending.providerUpdatedAt != provider.updatedAt {
                        pending.providerUpdatedAt = provider.updatedAt
                        mutatedProviders = true
                    }
                } else {
                    context.delete(pending)
                    mutatedProviders = true
                    activation = nil
                }
            } else {
                activation = nil
            }

            var bundleSucceeded = match.skippedCount == 0
            let credentialID = provider.credentialID
            if !restore(bundle.apiKey, account: credentialID.uuidString) {
                bundleSucceeded = false
            }
            if let keys = bundle.extraAPIKeys, !keys.isEmpty {
                if let value = KeychainService.encodedExtraAPIKeys(keys) {
                    if !restore(value, account: KeychainService.extraKeysAccount(providerID: credentialID)) {
                        bundleSucceeded = false
                    }
                } else {
                    summary.failedCredentialWrites += 1
                    bundleSucceeded = false
                }
            }
            if let timeout = bundle.idleTimeoutSeconds, timeout > 0,
               ProviderConnectionSettingsStore.shared.idleTimeoutSeconds(for: id) == 0 {
                ProviderConnectionSettingsStore.shared.setIdleTimeoutSeconds(timeout, for: id)
            }
            for (key, headerID) in match.headerIDs {
                if let value = bundle.secretHeaders[key] {
                    if !restore(value, account: KeychainService.headerAccount(providerID: credentialID, headerID: headerID)) {
                        bundleSucceeded = false
                    }
                }
            }

            if !bundle.isEnabled {
                if preExistingProviders[id] == nil && provider.isEnabled {
                    provider.isEnabled = false
                    mutatedProviders = true
                } else if case .enforce = tombstonePolicy {
                    let incomingUpdated = archived[id]?.updatedAt
                    let localPriorUpdated = preExistingProviders[id] ?? .distantPast
                    if (incomingUpdated == nil || incomingUpdated! >= localPriorUpdated) && provider.isEnabled {
                        provider.isEnabled = false
                        if let incomingUpdated { provider.updatedAt = incomingUpdated }
                        mutatedProviders = true
                    }
                }
            } else if let activation, bundleSucceeded,
                      provider.hasAuthentication || NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL) {
                provider.isEnabled = true
                context.delete(activation)
                mutatedProviders = true
            }
        }
        if mutatedProviders {
            try context.save()
        }
        if case .enforce = tombstonePolicy,
           !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            SystemIntegration.shared.refresh(context: context)
        }
        restore(payload.tavilyAPIKey, account: TavilySearchClient.keychainAccount)
        WebSearchClient.restoreExtraSearchSecrets(payload.extraSearchSecrets)
        if let incomingSearxng = payload.searxngBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingSearxng.isEmpty,
           (try? WebSearchClient.validatedSearXNGEndpoint(incomingSearxng)) != nil,
           AppPreferences.shared.searxngBaseURL.isEmpty {
            AppPreferences.shared.searxngBaseURL = incomingSearxng
        }
        if !context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            MCPServerStore.shared.restoreBearerTokens(payload.mcpBearerTokens, from: payload.archive.mcpServers ?? [])
            S3SyncCredentialsStore.restoreFromEncryptedBackup(
                config: payload.s3SyncConfig,
                secrets: payload.s3SyncSecrets
            )
        }
        if case .ignore = tombstonePolicy, let drafts = payload.drafts, !drafts.isEmpty {
            let store = draftStore ?? (context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) ? nil : ChatDraftStore.shared)
            if let store {
                let chatTitles = Dictionary(uniqueKeysWithValues: archive.conversations.map { ($0.id, $0.title) })
                for (id, draft) in drafts {
                    guard let title = chatTitles[id], !draft.isEmpty else { continue }
                    do {
                        switch try draftRecoveryTarget(for: draft, id: id, store: store, in: context) {
                        case .original:
                            if try store.restoreIfEmpty(draft, for: id) { summary.drafts += 1 }
                        case .unchanged, .previouslyRecovered:
                            summary.skipped += 1
                        case .separate(let recoveredID, let needsConversation):
                            if needsConversation {
                                let recovered = Conversation(id: recoveredID, title: String(localized: "找回的草稿 · \(title)"))
                                recovered.setFolderTag(String(localized: "找回的草稿"))
                                context.insert(recovered)
                                try context.save()
                            }
                            if try store.restoreIfEmpty(draft, for: recoveredID) { summary.conflictingDrafts += 1 }
                        }
                    } catch { summary.draftFailures += 1 }
                }
            }
        }
        NotificationCenter.default.post(name: .init("IOSBoxCredentialsChanged"), object: nil)
    }
}
