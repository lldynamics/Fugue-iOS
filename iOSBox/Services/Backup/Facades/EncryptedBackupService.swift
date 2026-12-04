import Foundation
import FugueCore
import SwiftData

/// Slim public entrypoint facade for password-encrypted backups, delegating envelope cryptography
/// to `EncryptedBackupEnvelopeCrypto`, snapshot extraction to `BackupExportBuilder`, and
/// credential/draft restoration to `BackupCredentialRestorer`.
enum EncryptedBackupService {
    typealias Envelope = EncryptedBackupEnvelope
    typealias ProviderSecretBundle = BackupProviderSecretBundle
    typealias CredentialMatch = BackupCredentialMatch
    typealias DraftRecoveryTarget = BackupDraftRecoveryTarget
    typealias FullPayload = EncryptedBackupFullPayload

    static var envelopeMagic: String { EncryptedBackupEnvelopeCrypto.envelopeMagic }
    static var minimumPasswordCharacters: Int { EncryptedBackupEnvelopeCrypto.minimumPasswordCharacters }

    @MainActor
    static func credentialMatch(
        _ bundle: ProviderSecretBundle,
        source: ProviderBackup?,
        local: ProviderConfig?
    ) -> CredentialMatch {
        BackupCredentialRestorer.credentialMatch(bundle, source: source, local: local)
    }

    @MainActor
    static func draftRecoveryTarget(
        for draft: ChatDraft,
        id: UUID,
        store: ChatDraftStore,
        in context: ModelContext
    ) throws -> DraftRecoveryTarget {
        try BackupCredentialRestorer.draftRecoveryTarget(for: draft, id: id, store: store, in: context)
    }

    static func isValidExportPassword(_ password: String) -> Bool {
        EncryptedBackupEnvelopeCrypto.isValidExportPassword(password)
    }

    static func isEncryptedBackup(_ data: Data) -> Bool {
        EncryptedBackupEnvelopeCrypto.isEncryptedBackup(data)
    }

    nonisolated static func isEncryptedBackupFile(at url: URL) -> Bool {
        EncryptedBackupEnvelopeCrypto.isEncryptedBackupFile(at: url)
    }

    @MainActor
    static func makeExportPayload(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        draftStore: ChatDraftStore? = nil
    ) throws -> FullPayload {
        try BackupExportBuilder.makeExportPayload(
            context: context,
            knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore,
            draftStore: draftStore
        )
    }

    static func payloadWithSecrets(archive: BackupArchive, context: ModelContext) throws -> FullPayload {
        try BackupExportBuilder.payloadWithSecrets(archive: archive, context: context)
    }

    nonisolated static func encryptPayload(_ payload: FullPayload, password: String) throws -> Data {
        try EncryptedBackupEnvelopeCrypto.encryptPayload(payload, password: password)
    }

    @MainActor
    static func exportEncryptedData(
        context: ModelContext,
        password: String,
        knowledgeStore: PresetKnowledgeStore = .shared
    ) throws -> Data {
        guard isValidExportPassword(password) else { throw EncryptedBackupError.emptyPassword }
        let payload = try makeExportPayload(context: context, knowledgeStore: knowledgeStore)
        return try encryptPayload(payload, password: password)
    }

    @MainActor
    static func exportEncryptedTemporaryFile(
        context: ModelContext,
        password: String,
        knowledgeStore: PresetKnowledgeStore = .shared,
        includeDrafts: Bool = false
    ) async throws -> URL {
        try await BackupExportBuilder.exportEncryptedTemporaryFile(
            context: context,
            password: password,
            knowledgeStore: knowledgeStore,
            includeDrafts: includeDrafts
        )
    }

    nonisolated static func decryptFile(at url: URL, password: String, staging: BackupBlobStaging? = nil) throws -> FullPayload {
        try EncryptedBackupEnvelopeCrypto.decryptFile(at: url, password: password, staging: staging)
    }

    static func writeEncryptedTemporaryFile(_ data: Data) throws -> URL {
        try EncryptedBackupEnvelopeCrypto.writeEncryptedTemporaryFile(data)
    }

    nonisolated static func decryptPayload(data: Data, password: String) throws -> FullPayload {
        try EncryptedBackupEnvelopeCrypto.decryptPayload(data: data, password: password)
    }

    @MainActor
    static func applyDecryptedPayload(
        _ payload: FullPayload,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore,
        draftStore: ChatDraftStore? = nil,
        profileScope: String = "default",
        staging: BackupBlobStaging? = nil,
        restoreSecret: (String, String) -> Bool = KeychainService.shared.restoreSecretIfMissing
    ) throws -> ImportSummary {
        guard PersistenceController.canCommitUserData(in: context) else { throw BackupError.storageUnavailable }
        try BackupArchiveValidator.validateRestoredAttachments(
            archive: payload.archive,
            drafts: payload.drafts,
            store: staging?.store ?? .shared
        )
        guard Set(payload.providerSecrets.map(\.providerID)).count == payload.providerSecrets.count else {
            throw BackupError.conflictingIDs
        }
        let preExistingProviders = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<ProviderConfig>()).map { ($0.id, $0.updatedAt) }
        )
        let bundles = Dictionary(uniqueKeysWithValues: payload.providerSecrets.map { ($0.providerID, $0) })
        var archive = payload.archive
        for i in archive.providers.indices where archive.providers[i].baseURL.isEmpty {
            guard let bundle = bundles[archive.providers[i].id],
                  BackupCredentialRestorer.validDestination(bundle.rawBaseURL) else { continue }
            archive.providers[i].baseURL = bundle.rawBaseURL
        }
        let providersAwaitingCredentials: Set<UUID>
        if case .enforce = tombstonePolicy {
            providersAwaitingCredentials = Set(payload.providerSecrets.filter(\.isEnabled).map(\.providerID))
        } else {
            providersAwaitingCredentials = []
        }
        var summary = try BackupImportCoordinator.apply(
            .full(archive),
            to: context,
            knowledgeStore: knowledgeStore,
            tombstonePolicy: tombstonePolicy,
            profileScope: profileScope,
            staging: staging,
            stagedDrafts: payload.drafts,
            providersAwaitingCredentials: providersAwaitingCredentials
        )
        try BackupCredentialRestorer.applySecretsAndDrafts(
            payload: payload,
            archive: archive,
            preExistingProviders: preExistingProviders,
            summary: &summary,
            to: context,
            tombstonePolicy: tombstonePolicy,
            draftStore: draftStore,
            profileScope: profileScope,
            restoreSecret: restoreSecret
        )
        return summary
    }

    @MainActor
    static func decryptAndApply(
        data: Data,
        password: String,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore
    ) throws -> ImportSummary {
        let payload = try decryptPayload(data: data, password: password)
        return try applyDecryptedPayload(
            payload,
            to: context,
            knowledgeStore: knowledgeStore,
            tombstonePolicy: tombstonePolicy
        )
    }

    @MainActor
    static func decryptAndApplyAsync(
        data: Data,
        password: String,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore
    ) async throws -> ImportSummary {
        let payload = try await Task.detached(priority: .userInitiated) {
            try decryptPayload(data: data, password: password)
        }.value
        return try applyDecryptedPayload(
            payload,
            to: context,
            knowledgeStore: knowledgeStore,
            tombstonePolicy: tombstonePolicy
        )
    }
}
