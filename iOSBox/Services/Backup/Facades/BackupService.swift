import Foundation
import FugueCore
import SwiftData

/// Slim public entrypoint facade for plain & V2 backup export, validation, decoding, and transactional import.
enum BackupService {
    typealias DecodedBackup = BackupDecodedArchive
    typealias JSONImportShape = BackupJSONImportShape

    static var maximumFileBytes: Int { BackupArchiveValidator.maximumFileBytes }
    static var maximumArchiveRevisions: Int { BackupArchiveValidator.maximumArchiveRevisions }
    static var maximumJSONImportRecords: Int { BackupArchiveValidator.maximumJSONImportRecords }

    // MARK: - Validation & Serialization

    static func validateRestoredAttachments(archive: BackupArchive, drafts: [UUID: ChatDraft]?, store: CASBlobStore) throws {
        try BackupArchiveValidator.validateRestoredAttachments(archive: archive, drafts: drafts, store: store)
    }

    static func validateFileSize(_ bytes: Int) throws {
        try BackupArchiveValidator.validateFileSize(bytes)
    }

    static func makeEncoder() -> JSONEncoder { BackupArchiveValidator.makeEncoder() }
    static func makeDecoder() -> JSONDecoder { BackupArchiveValidator.makeDecoder() }

    // MARK: - Export

    @MainActor
    static func makeArchive(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        friendMemoryStore: FriendMemoryStore? = nil
    ) throws -> BackupArchive {
        try BackupExportBuilder.makeArchive(
            context: context,
            knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore,
            friendMemoryStore: friendMemoryStore
        )
    }

    @MainActor
    static func makeV2Payload(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstoneStore: SyncTombstoneStore? = nil,
        includeSecrets: Bool,
        draftStore: ChatDraftStore? = nil,
        casStore: CASBlobStore = .shared
    ) async throws -> EncryptedBackupFullPayload {
        try await BackupExportBuilder.makeV2Payload(
            context: context,
            knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore,
            includeSecrets: includeSecrets,
            draftStore: draftStore,
            casStore: casStore
        )
    }

    @MainActor
    static func makeV2Snapshot(context: ModelContext, knowledgeStore: PresetKnowledgeStore = .shared,
                               tombstoneStore: SyncTombstoneStore? = nil, includeSecrets: Bool,
                               draftStore: ChatDraftStore? = nil, casStore: CASBlobStore = .shared) async throws -> BackupExportBuilder.V2Snapshot {
        try await BackupExportBuilder.makeV2Snapshot(context: context, knowledgeStore: knowledgeStore,
            tombstoneStore: tombstoneStore, includeSecrets: includeSecrets, draftStore: draftStore, casStore: casStore)
    }

    @MainActor
    static func stableSnapshot<T>(in context: ModelContext, build: @MainActor (ModelContainer) async throws -> T) async throws -> T {
        try await BackupExportBuilder.stableSnapshot(in: context, build: build)
    }

    static func snapshot(_ c: Conversation, forExport: Bool = false, includeMessages: Bool = true) -> ConversationBackup {
        BackupExportBuilder.snapshot(c, forExport: forExport, includeMessages: includeMessages)
    }

    static func encode(_ archive: BackupArchive) throws -> Data {
        try BackupExportBuilder.encode(archive)
    }

    static func writeToTemporaryFile(_ data: Data, now: Date = Date()) throws -> URL {
        try BackupExportBuilder.writeToTemporaryFile(data, now: now)
    }

    @MainActor
    static func exportPlainV2TemporaryFile(
        context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        now: Date = Date()
    ) async throws -> URL {
        try await BackupExportBuilder.exportPlainV2TemporaryFile(context: context, knowledgeStore: knowledgeStore, now: now)
    }

    // MARK: - Clear / Undo & Import

    @MainActor
    static func clearMessages(in conversation: Conversation, context: ModelContext) throws -> ConversationBackup {
        try BackupImportCoordinator.clearMessages(in: conversation, context: context)
    }

    @MainActor
    static func undoClear(_ saved: ConversationBackup, in context: ModelContext) throws {
        try BackupImportCoordinator.undoClear(saved, in: context)
    }

    static func stageImportFile(from url: URL, maximumBytes: Int = maximumFileBytes) throws -> URL {
        try BackupFileDecoder.stageImportFile(from: url, maximumBytes: maximumBytes)
    }

    static func decodeFile(at url: URL, staging: BackupBlobStaging? = nil) throws -> DecodedBackup {
        try BackupFileDecoder.decodeFile(at: url, staging: staging)
    }

    static func decode(_ data: Data) throws -> DecodedBackup {
        try BackupFileDecoder.decode(data)
    }

    @MainActor
    @discardableResult
    static func apply(
        _ backup: DecodedBackup,
        to context: ModelContext,
        knowledgeStore: PresetKnowledgeStore = .shared,
        tombstonePolicy: SyncTombstonePolicy = .ignore,
        friendMemoryStore: FriendMemoryStore? = nil,
        profileScope: String = "default",
        staging: BackupBlobStaging? = nil,
        stagedDrafts: [UUID: ChatDraft]? = nil,
        providersAwaitingCredentials: Set<UUID> = []
    ) throws -> ImportSummary {
        try BackupImportCoordinator.apply(
            backup,
            to: context,
            knowledgeStore: knowledgeStore,
            tombstonePolicy: tombstonePolicy,
            friendMemoryStore: friendMemoryStore,
            profileScope: profileScope,
            staging: staging,
            stagedDrafts: stagedDrafts,
            providersAwaitingCredentials: providersAwaitingCredentials
        )
    }
}
