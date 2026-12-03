import CryptoKit
import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import SwiftData

// MARK: - V2 Hot / Cold Payloads

struct FugueV2HotStatePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
    var webDAVRevisionID: UUID? = nil
    var exportedAt: Date
    var appVersion: String
    var providers: [ProviderBackup]
    var presets: [PresetBackup]
    var hotConversations: [ConversationBackup]
    var requests: [RequestRecord.Snapshot]?
    var memories: [PersonalMemory.Snapshot]?
    var books: [BookVolume.Snapshot]?
    var personaProfiles: [GroupMember]?
    var shelfPositions: [ShelfReadingState.Position]?
    var tombstones: [SyncTombstone]?
    var englishCoach: EnglishCoachStore.PersistedState?
    var annotations: [ReadingAnnotation.Snapshot]?
    var memoryCollections: [NamedMemoryCollection]?
    var friendMemories: FriendMemoryStore.PersistedState?
    var blindCases: [BlindCase]? = nil
    var capabilityProbes: [CapabilityProbe.Snapshot]? = nil
    var mcpServers: [MCPServerConfig]? = nil
    var providerSecrets: [EncryptedBackupService.ProviderSecretBundle]?
    var tavilyAPIKey: String?
    var extraSearchSecrets: [String: String]? = nil
    var searxngBaseURL: String? = nil
    var mcpBearerTokens: [String: String]? = nil
    var s3SyncConfig: S3SyncConfig? = nil
    var s3SyncSecrets: [String: String]? = nil
    var drafts: [UUID: ChatDraft]?
}

struct FugueV2ColdArchivePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
    var webDAVRevisionID: UUID? = nil
    var conversations: [ConversationBackup]
}

struct FugueV2SyncPushStats: Equatable, Sendable {
    var uploadedBlobCount: Int = 0
    var skippedBlobCount: Int = 0
    var uploadedColdArchive: Bool = false
    var uploadedHotState: Bool = false
    var uploadedManifest: Bool = false
}

struct FugueV2SyncPullResult {
    let payload: EncryptedBackupService.FullPayload
    let manifest: FugueV2Manifest
    let manifestMetadata: WebDAVRemoteMetadata
    let downloadedBlobCount: Int
    let reusedCachedColdArchive: Bool
    let snapshotLineage: WebDAVSnapshotLineage?
}

// MARK: - Partitioning & Digest Helpers

/// Owns verified import files for the life of a recovery preview.
final class BackupBlobStaging: Sendable {
    let store = CASBlobStore(rootDirectory: FileManager.default.temporaryDirectory
        .appendingPathComponent("fugue-preview-" + UUID().uuidString, isDirectory: true))

    deinit { try? FileManager.default.removeItem(at: store.rootDirectory) }

    func commit(archive: BackupArchive, drafts: [UUID: ChatDraft]?, bookDigests: Set<String> = [],
                to destination: CASBlobStore = .shared) throws {
        try BackupService.validateRestoredAttachments(archive: archive, drafts: drafts, store: store)
        let digests = FugueV2Packager.referencedDigests(in: archive, drafts: drafts).union(bookDigests)
        for digest in digests {
            guard try store.retainVerifiedBlob(digest: digest) else { throw BackupError.unrecognizedFormat }
        }
        for digest in digests {
            guard let bytes = store.loadData(forDigest: digest) else { throw BackupError.unrecognizedFormat }
            try destination.restoreData(bytes, digest: digest)
        }
    }
}

enum FugueV2Packager {
    private static func makeEncoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func collectAndExternalizeBlobs(
        archive: inout BackupArchive,
        drafts: inout [UUID: ChatDraft]?,
        casStore: CASBlobStore
    ) throws -> Set<String> {
        var referenced = Set<String>()

        func absorb(_ attachment: MessageAttachment) -> MessageAttachment {
            let ext = (try? attachment.externalized(into: casStore)) ?? attachment
            referenced.formUnion(ext.referencedCASDigests())
            return ext
        }

        for ci in archive.conversations.indices {
            for mi in archive.conversations[ci].messages.indices {
                archive.conversations[ci].messages[mi].attachments = archive.conversations[ci].messages[mi].attachments.map(absorb)
                if var meta = archive.conversations[ci].messages[mi].assistanceMetadata {
                    for ri in meta.revisions.indices {
                        meta.revisions[ri].attachments = meta.revisions[ri].attachments.map(absorb)
                    }
                    for di in (meta.arenaDecisions ?? []).indices {
                        for ai in meta.arenaDecisions![di].answers.indices {
                            meta.arenaDecisions![di].answers[ai].attachments = meta.arenaDecisions![di].answers[ai].attachments.map(absorb)
                        }
                    }
                    archive.conversations[ci].messages[mi].assistanceMetadata = meta
                }
            }
        }

        if var books = archive.books {
            for bi in books.indices {
                if let data = books[bi].originalPDFData {
                    books[bi].originalPDFDigest = try casStore.storeData(data)
                    books[bi].originalPDFData = nil
                }
                if let digest = books[bi].originalPDFDigest { referenced.insert(digest) }
                if let manifest = books[bi].chapterManifest, !manifest.isEmpty {
                    for meta in manifest {
                        let d = meta.blobDigest.lowercased()
                        referenced.insert(d)
                        // Ensure legacy inline chapters are written to CAS if not yet on disk.
                        if !casStore.contains(digest: d),
                           books[bi].chapters.indices.contains(meta.index) {
                            _ = try? casStore.storeText(books[bi].chapters[meta.index].text)
                        }
                    }
                    books[bi].chapters = []
                } else if !books[bi].chapters.isEmpty {
                    let manifest = try BookChapterCASHelper.shardChapters(books[bi].chapters, into: casStore)
                    for meta in manifest {
                        referenced.insert(meta.blobDigest.lowercased())
                    }
                    books[bi].chapterManifest = manifest
                    books[bi].chapters = []
                }
            }
            archive.books = books
        }

        if var blindCases = archive.blindCases {
            for i in blindCases.indices where !blindCases[i].attachments.isEmpty {
                blindCases[i].attachments = blindCases[i].attachments.map(absorb)
            }
            archive.blindCases = blindCases
        }

        if var draftMap = drafts {
            for id in draftMap.keys {
                if var d = draftMap[id], !d.attachments.isEmpty {
                    d.attachments = d.attachments.map(absorb)
                    draftMap[id] = d
                }
            }
            drafts = draftMap
        }

        return referenced
    }

    static func partitionPayload(
        _ fullPayload: EncryptedBackupService.FullPayload,
        isEncrypted: Bool,
        now: Date = Date(),
        deviceID: String = currentDeviceID(),
        casStore: CASBlobStore = .shared,
        previousRemoteRevision: FugueV2Manifest? = nil,
        previousRetention: WebDAVRevisionRetention? = nil,
        trackWebDAVRevisions: Bool = false
    ) throws -> (
        manifest: FugueV2Manifest,
        hotData: Data,
        coldData: Data?,
        blobDigests: [String],
        revisionIDs: [WebDAVRevisionKind: UUID]
    ) {
        var mutableArchive = fullPayload.archive
        if !isEncrypted { mutableArchive.removePrivateSubscriptionURLs() }
        var mutableDrafts = fullPayload.drafts
        let digests = try collectAndExternalizeBlobs(
            archive: &mutableArchive,
            drafts: &mutableDrafts,
            casStore: casStore
        )

        var hotConvs: [ConversationBackup] = []
        var coldConvs: [ConversationBackup] = []
        for conv in mutableArchive.conversations {
            if FugueV2Crypto.isConversationHot(conv.updatedAt, relativeTo: now) {
                hotConvs.append(conv)
            } else {
                coldConvs.append(conv)
            }
        }

        var hotState = FugueV2HotStatePayload(
            formatVersion: FugueV2Constants.formatVersion,
            exportedAt: mutableArchive.exportedAt,
            appVersion: mutableArchive.appVersion,
            providers: mutableArchive.providers,
            presets: mutableArchive.presets,
            hotConversations: hotConvs,
            requests: mutableArchive.requests,
            memories: mutableArchive.memories,
            books: mutableArchive.books,
            personaProfiles: mutableArchive.personaProfiles,
            shelfPositions: mutableArchive.shelfPositions,
            tombstones: mutableArchive.tombstones,
            englishCoach: mutableArchive.englishCoach,
            annotations: mutableArchive.annotations,
            memoryCollections: mutableArchive.memoryCollections,
            friendMemories: mutableArchive.friendMemories,
            blindCases: mutableArchive.blindCases,
            capabilityProbes: mutableArchive.capabilityProbes,
            mcpServers: mutableArchive.mcpServers,
            providerSecrets: isEncrypted ? fullPayload.providerSecrets : nil,
            tavilyAPIKey: isEncrypted ? fullPayload.tavilyAPIKey : nil,
            extraSearchSecrets: isEncrypted ? fullPayload.extraSearchSecrets : nil,
            searxngBaseURL: isEncrypted ? fullPayload.searxngBaseURL : nil,
            mcpBearerTokens: isEncrypted ? fullPayload.mcpBearerTokens : nil,
            s3SyncConfig: isEncrypted ? fullPayload.s3SyncConfig : nil,
            s3SyncSecrets: isEncrypted ? fullPayload.s3SyncSecrets : nil,
            drafts: isEncrypted ? mutableDrafts : nil
        )

        let encoder = makeEncoder()
        let previous = previousRemoteRevision.flatMap { $0.usesRevisionPaths == true ? $0 : nil }
        let trackingRevisions = trackWebDAVRevisions && isEncrypted
        var revisionIDs: [WebDAVRevisionKind: UUID] = [:]
        let coldJSON: Data?
        let coldDigest: String?
        if coldConvs.isEmpty {
            coldJSON = nil
            coldDigest = nil
        } else {
            var coldPayload = FugueV2ColdArchivePayload(
                formatVersion: FugueV2Constants.formatVersion,
                conversations: coldConvs
            )
            var existingData: Data?
            if let previousDigest = previous?.coldRevisionDigest, trackingRevisions {
                coldPayload.webDAVRevisionID = previousRetention?.active.first { $0.kind == .cold }?.identity
                let candidate = try encoder.encode(coldPayload)
                if FugueV2Crypto.sha256Hex(of: candidate) == previousDigest { existingData = candidate }
            }
            if existingData == nil { coldPayload.webDAVRevisionID = trackingRevisions ? UUID() : nil }
            let data = try existingData ?? encoder.encode(coldPayload)
            coldJSON = data
            coldDigest = FugueV2Crypto.sha256Hex(of: data)
            revisionIDs[.cold] = coldPayload.webDAVRevisionID
        }

        let sortedDigests = digests.sorted()
        var reusedHotData: Data?
        // The export timestamp participates in configuration merges. Reuse it only when the
        // entire revision is unchanged, including cold conversations and referenced blobs.
        if let previous, previous.coldRevisionDigest == coldDigest,
           previous.knownBlobDigests.sorted() == sortedDigests {
            var candidate = hotState
            candidate.exportedAt = previous.exportedAt
            if trackingRevisions { candidate.webDAVRevisionID = previousRetention?.active.first { $0.kind == .hot }?.identity }
            let data = try encoder.encode(candidate)
            if FugueV2Crypto.sha256Hex(of: data) == previous.hotRevisionDigest {
                hotState = candidate
                reusedHotData = data
            }
        }
        if reusedHotData == nil, trackingRevisions { hotState.webDAVRevisionID = UUID() }
        revisionIDs[.hot] = hotState.webDAVRevisionID
        let hotJSON = try reusedHotData ?? encoder.encode(hotState)
        let hotDigest = FugueV2Crypto.sha256Hex(of: hotJSON)
        guard hotJSON.count <= FugueV2Constants.maximumArchiveBytes - (coldJSON?.count ?? 0) else {
            throw BackupError.fileTooLarge
        }
        let manifest = FugueV2Manifest(
            formatVersion: FugueV2Constants.formatVersion,
            exportedAt: hotState.exportedAt,
            appVersion: mutableArchive.appVersion,
            deviceID: isEncrypted ? deviceID : UUID().uuidString,
            hotRevisionDigest: hotDigest,
            coldRevisionDigest: coldDigest,
            knownBlobDigests: sortedDigests,
            hotConversationIDs: hotConvs.map(\.id),
            coldConversationIDs: coldConvs.map(\.id),
            isEncrypted: isEncrypted
        )

        return (manifest, hotJSON, coldJSON, sortedDigests, revisionIDs)
    }

    static func referencedDigests(in archive: BackupArchive, drafts: [UUID: ChatDraft]?) -> Set<String> {
        var digests = Set<String>()
        func collect(_ attachments: [MessageAttachment]) {
            for attachment in attachments { digests.formUnion(attachment.referencedCASDigests()) }
        }
        for chat in archive.conversations {
            for message in chat.messages {
                collect(message.attachments)
                if let metadata = message.assistanceMetadata {
                    for revision in metadata.revisions { collect(revision.attachments) }
                    for decision in metadata.arenaDecisions ?? [] {
                        for answer in decision.answers { collect(answer.attachments) }
                    }
                }
            }
        }
        for book in archive.books ?? [] {
            if let digest = book.originalPDFDigest { digests.insert(digest) }
            for chapter in book.chapterManifest ?? [] { digests.insert(chapter.blobDigest.lowercased()) }
        }
        if let drafts { for draft in drafts.values { collect(draft.attachments) } }
        for item in archive.blindCases ?? [] { collect(item.attachments) }
        return digests
    }

    static func validateManifest(_ manifest: FugueV2Manifest, encrypted: Bool) throws {
        guard [FugueV2Constants.formatVersion, FugueV2Constants.revisionedFormatVersion].contains(manifest.formatVersion),
              manifest.isEncrypted == encrypted,
              CASBlobStore.isValidDigest(manifest.hotRevisionDigest),
              manifest.coldRevisionDigest.map(CASBlobStore.isValidDigest) ?? true,
              manifest.knownBlobDigests.allSatisfy(CASBlobStore.isValidDigest),
              Set(manifest.knownBlobDigests).count == manifest.knownBlobDigests.count else {
            throw FugueV2CryptoError.invalidManifest
        }
    }

    static func assembleFullPayload(
        hotData: Data,
        coldData: Data?,
        manifest: FugueV2Manifest? = nil,
        loadChapters: Bool = true,
        casStore: CASBlobStore = .shared
    ) throws -> EncryptedBackupService.FullPayload {
        let decoder = makeDecoder()
        guard hotData.count <= FugueV2Constants.maximumArchiveBytes - (coldData?.count ?? 0) else { throw BackupError.fileTooLarge }
        if let manifest {
            guard FugueV2Crypto.sha256Hex(of: hotData) == manifest.hotRevisionDigest,
                  coldData.map(FugueV2Crypto.sha256Hex(of:)) == manifest.coldRevisionDigest else {
                throw FugueV2CryptoError.invalidManifest
            }
        }
        let hotShape = try decoder.decode(BackupService.JSONImportShape.self, from: hotData)
        if let coldData, !coldData.isEmpty {
            let coldShape = try decoder.decode(BackupService.JSONImportShape.self, from: coldData)
            guard hotShape.recordsUsed + coldShape.recordsUsed <= BackupService.maximumJSONImportRecords,
                  hotShape.revisionsUsed + coldShape.revisionsUsed <= BackupService.maximumArchiveRevisions else {
                throw BackupError.fileTooLarge
            }
        }
        let hot = try decoder.decode(FugueV2HotStatePayload.self, from: hotData)
        guard hot.formatVersion <= FugueV2Constants.formatVersion else {
            throw BackupError.newerFormat(hot.formatVersion)
        }

        var conversations = hot.hotConversations
        if let coldData, !coldData.isEmpty {
            let cold = try decoder.decode(FugueV2ColdArchivePayload.self, from: coldData)
            guard cold.formatVersion <= FugueV2Constants.formatVersion else {
                throw BackupError.newerFormat(cold.formatVersion)
            }
            conversations.append(contentsOf: cold.conversations)
        }

        for index in conversations.indices {
            conversations[index].assistanceSettings = conversations[index].assistanceSettings?.forPersonaBackup
        }

        var archive = BackupArchive(
            formatVersion: BackupArchive.currentFormatVersion,
            exportedAt: hot.exportedAt,
            appVersion: hot.appVersion,
            providers: hot.providers,
            presets: hot.presets,
            conversations: conversations,
            requests: hot.requests,
            memories: hot.memories,
            books: hot.books,
            personaProfiles: hot.personaProfiles,
            shelfPositions: hot.shelfPositions,
            tombstones: hot.tombstones,
            englishCoach: hot.englishCoach,
            annotations: hot.annotations,
            memoryCollections: hot.memoryCollections,
            friendMemories: hot.friendMemories,
            blindCases: hot.blindCases,
            capabilityProbes: hot.capabilityProbes,
            mcpServers: hot.mcpServers
        )
        if let manifest {
            let hotIDs = hot.hotConversations.map(\.id)
            let coldIDs = conversations.dropFirst(hotIDs.count).map(\.id)
            guard hotIDs == manifest.hotConversationIDs, coldIDs == manifest.coldConversationIDs,
                  referencedDigests(in: archive, drafts: hot.drafts).isSubset(of: Set(manifest.knownBlobDigests)) else {
                throw FugueV2CryptoError.invalidManifest
            }
        }
        if loadChapters { try loadBookChapters(in: &archive, from: casStore) }
        return EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: hot.providerSecrets ?? [],
            tavilyAPIKey: hot.tavilyAPIKey ?? "",
            extraSearchSecrets: hot.extraSearchSecrets,
            searxngBaseURL: hot.searxngBaseURL,
            mcpBearerTokens: hot.mcpBearerTokens,
            s3SyncConfig: hot.s3SyncConfig,
            s3SyncSecrets: hot.s3SyncSecrets,
            drafts: hot.drafts
        )
    }

    fileprivate static func loadBookChapters(in archive: inout BackupArchive, from casStore: CASBlobStore) throws {
        guard var books = archive.books else { return }
        var remaining = FugueV2Constants.maximumArchiveBytes
        for i in books.indices where books[i].chapters.isEmpty {
            let chapters = books[i].chapterManifest ?? []
            guard chapters.count <= BookManuscript.maximumChapters else { throw BackupError.fileTooLarge }
            var bookRemaining = BookManuscript.maximumTextBytes
            for chapter in chapters {
                let url = try casStore.fileURL(forDigest: chapter.blobDigest)
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= remaining, size <= bookRemaining else { throw BackupError.fileTooLarge }
                remaining -= size
                bookRemaining -= size
                guard let text = casStore.loadText(forDigest: chapter.blobDigest) else { throw BackupError.unrecognizedFormat }
                books[i].chapters.append(BookChapter(title: chapter.title, text: text))
            }
        }
        archive.books = books
    }

    static func writeStreamingArchiveFile(
        fullPayload: EncryptedBackupService.FullPayload,
        password: String?,
        to outputURL: URL,
        casStore: CASBlobStore = .shared
    ) throws {
        let isEncrypted = password != nil
        if let password, !FugueV2Crypto.isValidExportPassword(password) {
            throw EncryptedBackupError.emptyPassword
        }

        let partitioned = try partitionPayload(fullPayload, isEncrypted: isEncrypted, casStore: casStore)
        let encoder = makeEncoder()
        let stagingURL = outputURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        let writer = try ZIPFoundationContainerWriter(creatingAt: stagingURL)

        if let password {
            let salt = try FugueV2Crypto.randomSalt()
            let key = try FugueV2Crypto.deriveKey(
                password: password,
                salt: salt,
                iterations: FugueV2Constants.pbkdf2Iterations
            )
            let kdf = FugueV2KDFDocument(
                formatVersion: FugueV2Constants.revisionedFormatVersion,
                saltBase64: salt.base64EncodedString(),
                isEncrypted: true
            )
            try writer.writeEntry(path: FugueV2Constants.kdfFileName, data: try encoder.encode(kdf), compressed: false)

            let hotEnc = try FugueV2Crypto.compressAndSeal(partitioned.hotData, using: key, aadContext: "hot-state")
            try writer.writeEntry(path: FugueV2Constants.hotStateEncryptedFileName, data: hotEnc, compressed: false)

            if let coldData = partitioned.coldData {
                let coldEnc = try FugueV2Crypto.compressAndSeal(coldData, using: key, aadContext: "cold-archive")
                try writer.writeEntry(path: FugueV2Constants.coldArchiveEncryptedFileName, data: coldEnc, compressed: false)
            }

            for digest in partitioned.blobDigests {
                try autoreleasepool {
                    guard let raw = casStore.loadData(forDigest: digest), FugueV2Crypto.sha256Hex(of: raw) == digest else {
                        throw BackupError.unrecognizedFormat
                    }
                    let name = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
                    let enc = try FugueV2Crypto.sealBlob(raw, digest: digest, using: key)
                    try writer.writeEntry(path: "\(FugueV2Constants.blobsDirectoryName)/\(name)", data: enc, compressed: false)
                }
            }

            var manifest = partitioned.manifest
            manifest.formatVersion = FugueV2Constants.revisionedFormatVersion
            manifest.usesKeyedBlobNames = true
            let manifestData = try encoder.encode(manifest)
            let manifestEnc = try FugueV2Crypto.compressAndSeal(manifestData, using: key, aadContext: "manifest")
            try writer.writeEntry(path: FugueV2Constants.manifestEncryptedFileName, data: manifestEnc, compressed: false)
        } else {
            let kdf = FugueV2KDFDocument(saltBase64: Data(repeating: 0, count: 16).base64EncodedString(), isEncrypted: false)
            try writer.writeEntry(path: FugueV2Constants.kdfFileName, data: try encoder.encode(kdf), compressed: false)
            try writer.writeEntry(path: FugueV2Constants.hotStatePlainFileName, data: partitioned.hotData, compressed: true)
            if let coldData = partitioned.coldData {
                try writer.writeEntry(path: FugueV2Constants.coldArchivePlainFileName, data: coldData, compressed: true)
            }
            for digest in partitioned.blobDigests {
                try autoreleasepool {
                    guard let raw = casStore.loadData(forDigest: digest), FugueV2Crypto.sha256Hex(of: raw) == digest else {
                        throw BackupError.unrecognizedFormat
                    }
                    try writer.writeEntry(path: "\(FugueV2Constants.blobsDirectoryName)/\(digest)", data: raw, compressed: true)
                }
            }
            try writer.writeEntry(path: FugueV2Constants.manifestPlainFileName, data: try encoder.encode(partitioned.manifest), compressed: true)
        }
        let size = try stagingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size else { throw BackupError.unrecognizedFormat }
        try BackupService.validateFileSize(size)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: outputURL)
        }
    }

    static func inspectArchiveFile(at url: URL) throws -> Bool {
        guard ZIPFoundationContainerReader.isZipFile(at: url) else {
            throw BackupError.unrecognizedFormat
        }
        let reader = try ZIPFoundationContainerReader(openingAt: url)
        guard let kdfData = try reader.readEntry(path: FugueV2Constants.kdfFileName) else {
            throw BackupError.unrecognizedFormat
        }
        let kdf = try makeDecoder().decode(FugueV2KDFDocument.self, from: kdfData)
        return kdf.isEncrypted
    }

    static func readStreamingArchiveFile(
        at url: URL,
        password: String?,
        casStore: CASBlobStore = .shared
    ) throws -> EncryptedBackupService.FullPayload {
        guard ZIPFoundationContainerReader.isZipFile(at: url) else {
            throw BackupError.unrecognizedFormat
        }
        let reader = try ZIPFoundationContainerReader(openingAt: url)
        let decoder = makeDecoder()
        guard let kdfData = try reader.readEntry(path: FugueV2Constants.kdfFileName) else {
            throw BackupError.unrecognizedFormat
        }
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard kdf.formatVersion <= FugueV2Constants.revisionedFormatVersion else {
            throw BackupError.newerFormat(kdf.formatVersion)
        }

        if kdf.isEncrypted {
            guard let password, !password.isEmpty,
                  let salt = Data(base64Encoded: kdf.saltBase64) else {
                throw EncryptedBackupError.wrongPasswordOrCorrupted
            }
            let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)
            guard let manifestEnc = try reader.readEntry(path: FugueV2Constants.manifestEncryptedFileName) else {
                throw EncryptedBackupError.invalidEnvelope
            }
            let manifestRaw = try FugueV2Crypto.openAndDecompress(manifestEnc, using: key, aadContext: "manifest")
            let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestRaw)
            guard manifest.formatVersion <= FugueV2Constants.revisionedFormatVersion else {
                throw BackupError.newerFormat(manifest.formatVersion)
            }

            try validateManifest(manifest, encrypted: kdf.isEncrypted)
            for digest in manifest.knownBlobDigests {
                try autoreleasepool {
                    let name = FugueV2Crypto.blobFileName(digest, key: key, keyed: manifest.usesKeyedBlobNames == true)
                    guard let blobEnc = try reader.readEntry(path: "\(FugueV2Constants.blobsDirectoryName)/\(name)") else { throw BackupError.unrecognizedFormat }
                    let raw = try FugueV2Crypto.openBlob(blobEnc, digest: digest, using: key)
                    guard FugueV2Crypto.sha256Hex(of: raw) == digest.lowercased() else {
                        throw EncryptedBackupError.wrongPasswordOrCorrupted
                    }
                    try casStore.restoreData(raw, digest: digest.lowercased())
                }
            }

            guard let hotEnc = try reader.readEntry(path: FugueV2Constants.hotStateEncryptedFileName) else {
                throw EncryptedBackupError.invalidEnvelope
            }
            let hotRaw = try FugueV2Crypto.openAndDecompress(hotEnc, using: key, aadContext: "hot-state")
            let coldRaw: Data?
            if let coldEnc = try reader.readEntry(path: FugueV2Constants.coldArchiveEncryptedFileName) {
                coldRaw = try FugueV2Crypto.openAndDecompress(coldEnc, using: key, aadContext: "cold-archive",
                                                               maxBytes: FugueV2Constants.maximumArchiveBytes - hotRaw.count)
            } else {
                coldRaw = nil
            }
            return try assembleFullPayload(hotData: hotRaw, coldData: coldRaw, manifest: manifest, casStore: casStore)
        } else {
            guard let manifestData = try reader.readEntry(path: FugueV2Constants.manifestPlainFileName) else {
                throw BackupError.unrecognizedFormat
            }
            let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestData)
            guard manifest.formatVersion <= FugueV2Constants.revisionedFormatVersion else {
                throw BackupError.newerFormat(manifest.formatVersion)
            }
            try validateManifest(manifest, encrypted: kdf.isEncrypted)
            for digest in manifest.knownBlobDigests {
                try autoreleasepool {
                    guard let raw = try reader.readEntry(path: "\(FugueV2Constants.blobsDirectoryName)/\(digest)") else { throw BackupError.unrecognizedFormat }
                    guard FugueV2Crypto.sha256Hex(of: raw) == digest.lowercased() else {
                        throw BackupError.unrecognizedFormat
                    }
                    try casStore.restoreData(raw, digest: digest.lowercased())
                }
            }
            guard let hotData = try reader.readEntry(path: FugueV2Constants.hotStatePlainFileName) else {
                throw BackupError.unrecognizedFormat
            }
            let coldData = try reader.readEntry(path: FugueV2Constants.coldArchivePlainFileName)
            return try assembleFullPayload(hotData: hotData, coldData: coldData, manifest: manifest, casStore: casStore)
        }
    }

    static func currentDeviceID() -> String {
        let key = "com.iosbox.fugueV2DeviceID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: key)
        return created
    }
}

// MARK: - WebDAV v2 Incremental Cold/Hot + Blob Sync Engine

/// Stores only the server's ciphertext. The manifest digest names the entry, and every
/// read still authenticates with the current server key and verifies the plaintext digest.
struct WebDAVColdArchiveCache: Sendable {
    let directory: URL

    func location(scope: String, digest: String) -> URL {
        directory.appendingPathComponent(scope, isDirectory: true).appendingPathComponent(digest)
    }

    func read(scope: String, digest: String, key: SymmetricKey, limit: Int) -> Data? {
        let url = location(scope: scope, digest: digest)
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes <= FugueV2Constants.maximumArchiveBytes + 1024 * 1024,
              let ciphertext = try? Data(contentsOf: url, options: .mappedIfSafe),
              let raw = try? FugueV2Crypto.openAndDecompress(ciphertext, using: key, aadContext: "cold-archive", maxBytes: limit),
              FugueV2Crypto.sha256Hex(of: raw) == digest else { return nil }
        return raw
    }

    func store(_ ciphertext: Data, scope: String, digest: String) {
        let url = location(scope: scope, digest: digest)
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ciphertext.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            for other in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where other.lastPathComponent != digest && CASBlobStore.isValidDigest(other.lastPathComponent) {
                try? FileManager.default.removeItem(at: other)
            }
        } catch {
            // A purge or full cache volume never prevents applying an authenticated remote snapshot.
        }
    }
}

enum FugueV2WebDAVSyncEngine {
    struct RemoteManifest {
        let key: SymmetricKey
        let manifest: FugueV2Manifest
        let metadata: WebDAVRemoteMetadata
        let retention: WebDAVRevisionRetention?
        let snapshotLineage: WebDAVSnapshotLineage?
        let kdf: FugueV2KDFDocument
    }

    private static func retentionScope(serverURL: String, manifestPath: String, username: String) throws -> String {
        let url = try WebDAVSyncService.resolvedTarget(serverURL: serverURL, remotePath: manifestPath).targetURL
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw WebDAVSyncError.invalidURL }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        components.scheme = scheme
        components.host = host
        if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
            components.port = nil
        }
        let account = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = [components.string ?? url.absoluteString, account]
        return FugueV2Crypto.sha256Hex(of: try JSONEncoder().encode(identity))
    }

    static func snapshotScope(serverURL: String, remotePath: String, username: String) throws -> String {
        try retentionScope(serverURL: serverURL,
                           manifestPath: "\(v2DirectoryPath(from: remotePath))/\(FugueV2Constants.manifestEncryptedFileName)",
                           username: username)
    }

    static func legacyFilePath(from configuredPath: String) -> String? {
        let path = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = path.split(separator: "/").last,
              ["enc", "json", FugueV2Constants.backupFileExtension].contains((String(name) as NSString).pathExtension.lowercased()) else {
            return nil
        }
        return path
    }

    static func v2DirectoryPath(from configuredPath: String) -> String {
        let clean = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let last = clean.last else { return "Fugue/v2" }
        var segments = clean
        if last == "fugue-sync.enc.json" {
            segments.removeLast()
        } else if legacyFilePath(from: configuredPath) != nil {
            // Keep the old file itself available for legacy import.
            segments[segments.count - 1] += ".sync"
        }
        if segments.last?.lowercased() != "v2" {
            segments.append("v2")
        }
        return segments.joined(separator: "/")
    }

    static func fetchManifest(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        session: URLSession? = nil
    ) async throws -> RemoteManifest? {
        let root = v2DirectoryPath(from: remotePath)
        let kdfPath = "\(root)/\(FugueV2Constants.kdfFileName)"
        let manifestPath = "\(root)/\(FugueV2Constants.manifestEncryptedFileName)"

        let kdfData: Data
        do {
            let (data, meta) = try await WebDAVSyncService.downloadRawData(
                serverURL: serverURL, remotePath: kdfPath, username: username, password: password, maxBytes: 4096, session: session
            )
            guard !meta.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
            kdfData = data
        } catch WebDAVSyncError.remoteNotFound { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard kdf.isEncrypted, kdf.algorithm == FugueV2Constants.kdfAlgorithm,
              kdf.formatVersion == FugueV2Constants.formatVersion,
              let salt = Data(base64Encoded: kdf.saltBase64) else {
            throw WebDAVSyncError.notEncryptedBackup
        }
        let key = try FugueV2Crypto.deriveKey(password: passphrase, salt: salt, iterations: kdf.iterations)

        let (manifestEnc, manifestMeta) = try await WebDAVSyncService.downloadRawData(
            serverURL: serverURL,
            remotePath: manifestPath,
            username: username,
            password: password,
            session: session
        )
        guard !manifestMeta.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
        let manifestRaw = try FugueV2Crypto.openRemoteManifest(manifestEnc, using: key)
        let document = try decoder.decode(WebDAVManifestDocument.self, from: manifestRaw)
        try FugueV2Packager.validateManifest(document.manifest, encrypted: true)
        let scope = try retentionScope(serverURL: serverURL, manifestPath: manifestPath, username: username)
        let retention = !manifestMeta.wasRedirected && document.revisionRetention?.scope == scope
            ? document.revisionRetention : nil
        return RemoteManifest(key: key, manifest: document.manifest, metadata: manifestMeta, retention: retention,
                              snapshotLineage: document.snapshotLineage, kdf: kdf)
    }

    static func push(
        fullPayload: EncryptedBackupService.FullPayload,
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        expectedManifestMeta: WebDAVRemoteMetadata,
        writeLock: WebDAVSyncService.WriteLock? = nil,
        overwriteUnconditionally: Bool = false,
        casStore: CASBlobStore = .shared,
        validateConfiguration: @escaping @MainActor @Sendable () throws -> Void = {},
        localCheckpoint: UUID? = nil,
        requireTrustedSnapshot: Bool = false,
        session: URLSession? = nil
    ) async throws -> (metadata: WebDAVRemoteMetadata, manifest: FugueV2Manifest, stats: FugueV2SyncPushStats, checkpoint: UUID) {
        try await validateConfiguration()
        let root = v2DirectoryPath(from: remotePath)
        let kdfPath = "\(root)/\(FugueV2Constants.kdfFileName)"
        let manifestPath = "\(root)/\(FugueV2Constants.manifestEncryptedFileName)"
        // Reuse remote KDF + manifest if available so already-uploaded immutable blobs and unchanged
        // cold archives remain decryptable under the exact same key and never get re-uploaded.
        let remoteInfo: RemoteManifest?
        do {
            remoteInfo = try await fetchManifest(
                serverURL: serverURL,
                remotePath: remotePath,
                username: username,
                password: password,
                passphrase: passphrase,
                session: session
            )
        } catch WebDAVSyncError.remoteNotFound {
            remoteInfo = nil
        }
        if requireTrustedSnapshot && !overwriteUnconditionally {
            try validateSnapshot(remoteInfo?.snapshotLineage, exists: remoteInfo != nil, checkpoint: localCheckpoint)
            guard remoteInfo?.snapshotLineage?.id == localCheckpoint else { throw WebDAVSyncError.preconditionFailed }
        }

        if !overwriteUnconditionally {
            if !expectedManifestMeta.exists {
                if remoteInfo != nil {
                    throw WebDAVSyncError.preconditionFailed
                }
            } else {
                guard let actualMeta = remoteInfo?.metadata else {
                    throw WebDAVSyncError.preconditionFailed
                }
                if let expectedETag = expectedManifestMeta.etag,
                   WebDAVSyncService.isStrongETag(expectedETag),
                   let actualETag = actualMeta.etag,
                   actualETag != expectedETag {
                    throw WebDAVSyncError.preconditionFailed
                }
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let directories = WebDAVSyncService.UploadDirectories()
        let key: SymmetricKey
        let expectedKDF: FugueV2KDFDocument
        if let existing = remoteInfo {
            guard existing.kdf.iterations >= FugueV2Constants.pbkdf2Iterations else { throw FugueV2CryptoError.invalidKDF }
            key = existing.key
            expectedKDF = existing.kdf
            if !existing.metadata.wasRedirected {
                let target = try WebDAVSyncService.resolvedTarget(serverURL: serverURL, remotePath: manifestPath)
                await directories.record(target.parentDirectories)
            }
        } else {
            let salt = try FugueV2Crypto.randomSalt()
            let proposed = FugueV2KDFDocument(saltBase64: salt.base64EncodedString(), isEncrypted: true)
            let kdf: FugueV2KDFDocument
            do {
                try await validateConfiguration()
                _ = try await WebDAVSyncService.uploadRawData(
                    try encoder.encode(proposed), contentType: "application/json; charset=utf-8",
                    serverURL: serverURL, remotePath: kdfPath, username: username, password: password,
                    ifNoneMatchStar: true, directories: directories, validateConfiguration: validateConfiguration, session: session
                )
                let (stored, _) = try await readBack(kdfPath, maxBytes: 4096)
                guard (try? JSONDecoder().decode(FugueV2KDFDocument.self, from: stored)) == proposed else {
                    throw WebDAVSyncError.unverifiedPublication
                }
                kdf = proposed
            } catch WebDAVSyncError.preconditionFailed {
                // Another writer, or an interrupted first upload, already created this collection.
                let (data, meta) = try await WebDAVSyncService.downloadRawData(
                    serverURL: serverURL, remotePath: kdfPath, username: username, password: password,
                    maxBytes: 4096, session: session
                )
                guard !meta.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
                kdf = try JSONDecoder().decode(FugueV2KDFDocument.self, from: data)
            }
            guard kdf.formatVersion == FugueV2Constants.formatVersion, kdf.isEncrypted,
                  kdf.algorithm == FugueV2Constants.kdfAlgorithm,
                  kdf.iterations >= FugueV2Constants.pbkdf2Iterations,
                  let effectiveSalt = Data(base64Encoded: kdf.saltBase64) else { throw FugueV2CryptoError.invalidKDF }
            key = try FugueV2Crypto.deriveKey(password: passphrase, salt: effectiveSalt, iterations: kdf.iterations)
            expectedKDF = kdf
        }

        // An already-published identity can only be reused in a conditional successor.
        // A force write or a writer without a reliable predecessor always gets fresh IDs.
        let predecessor = remoteInfo.flatMap { remote -> RemoteManifest? in
            guard !overwriteUnconditionally, !remote.metadata.wasRedirected else { return nil }
            let hasValidator = remote.metadata.exactStrongETag.map { $0 == expectedManifestMeta.etag } ?? false
            return hasValidator || writeLock != nil ? remote : nil
        }
        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore,
            previousRemoteRevision: predecessor?.manifest,
            previousRetention: predecessor?.retention,
            trackWebDAVRevisions: true
        )
        let knownRemoteBlobs = Set(remoteInfo?.manifest.knownBlobDigests ?? [])
        let migrateNames = remoteInfo?.manifest.usesKeyedBlobNames != true
        var pushStats = FugueV2SyncPushStats()

        let directoryPath = "\(root)/\(FugueV2Constants.blobsDirectoryName)"
        let knownHere = migrateNames || overwriteUnconditionally ? [] : knownRemoteBlobs.intersection(partitioned.blobDigests)
        let previousTags = predecessor?.retention?.verifiedBlobTags ?? [:]
        var nextTags: [String: String] = [:]
        func recordTag(_ tag: String?, for digest: String) {
            if let tag, tag.utf8.count <= 256, nextTags.count < 8192 { nextTags[digest] = tag }
        }
        var listed: [String: WebDAVBlobListing.File] = [:]
        if knownHere.count >= 8 {
            try await validateConfiguration()
            let names = Set(knownHere.map { FugueV2Crypto.blobFileName($0, key: key, keyed: true) })
            listed = try await WebDAVSyncService.listedBlobs(serverURL: serverURL, directoryPath: directoryPath, wanted: names,
                                                            username: username, password: password, session: session)
        }

        @Sendable func readBack(_ path: String, maxBytes: Int = BackupService.maximumFileBytes) async throws -> (Data, WebDAVRemoteMetadata) {
            try Task.checkCancellation()
            try await validateConfiguration()
            do {
                let (bytes, metadata) = try await WebDAVSyncService.downloadRawData(
                    serverURL: serverURL, remotePath: path, username: username, password: password,
                    maxBytes: maxBytes, session: session
                )
                try await validateConfiguration()
                guard !metadata.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
                return (bytes, metadata)
            } catch WebDAVSyncError.remoteNotFound {
                throw WebDAVSyncError.unverifiedPublication
            } catch WebDAVSyncError.payloadTooLarge {
                throw WebDAVSyncError.unverifiedPublication
            }
        }

        @Sendable func verifyBlob(_ path: String, digest: String, maxBytes: Int = BackupService.maximumFileBytes) async throws -> String? {
            let (sealed, metadata) = try await readBack(path, maxBytes: maxBytes)
            guard let bytes = try? FugueV2Crypto.openBlob(sealed, digest: digest, using: key),
                  FugueV2Crypto.sha256Hex(of: bytes) == digest else { throw WebDAVSyncError.unverifiedPublication }
            return metadata.exactStrongETag
        }

        // Small, positively listed objects can be read in batches. Uploads and large object
        // reads stay serial, so concurrent verification has a fixed response memory budget.
        let parallelBlobLimit = 2 * 1024 * 1024
        let parallelReads = 4
        var batch: [(path: String, digest: String)] = []
        func verifyBatch(_ objects: [(path: String, digest: String)]) async throws {
            try await withThrowingTaskGroup(of: (String, String?).self) { group in
                for object in objects {
                    group.addTask {
                        (object.digest, try await verifyBlob(object.path, digest: object.digest, maxBytes: parallelBlobLimit + 64))
                    }
                }
                for try await (digest, tag) in group { recordTag(tag, for: digest) }
            }
        }

        // 1. Verify reusable immutable blobs and repair confirmed gaps in the remote directory.
        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            try await validateConfiguration()
            let lower = digest.lowercased()
            let name = FugueV2Crypto.blobFileName(lower, key: key, keyed: true)
            let blobPath = "\(directoryPath)/\(name)"
            if let entry = listed[name] {
                if let tag = entry.etag, tag == previousTags[lower] {
                    recordTag(tag, for: lower)
                    pushStats.skippedBlobCount += 1
                    continue
                }
                if let localFile = try? casStore.fileURL(forDigest: lower),
                   let size = try? localFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size <= parallelBlobLimit {
                    batch.append((blobPath, lower))
                    if batch.count == parallelReads {
                        try await verifyBatch(batch)
                        pushStats.skippedBlobCount += batch.count
                        batch.removeAll(keepingCapacity: true)
                    }
                    continue
                }
                recordTag(try await verifyBlob(blobPath, digest: lower), for: lower)
                pushStats.skippedBlobCount += 1
                continue
            }
            if knownHere.contains(lower) {
                let found = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: blobPath, username: username, password: password, session: session
                )
                if found.exists {
                    if let tag = found.exactStrongETag, tag == previousTags[lower] {
                        recordTag(tag, for: lower)
                    } else {
                        recordTag(try await verifyBlob(blobPath, digest: lower), for: lower)
                    }
                    pushStats.skippedBlobCount += 1
                    continue
                }
            }
            guard let rawBlob = casStore.loadData(forDigest: lower), FugueV2Crypto.sha256Hex(of: rawBlob) == lower else {
                throw BackupError.unrecognizedFormat
            }
            let sealedBlob = try FugueV2Crypto.sealBlob(rawBlob, digest: lower, using: key)
            try await validateConfiguration()
            _ = try await WebDAVSyncService.uploadRawData(
                sealedBlob,
                contentType: "application/octet-stream",
                serverURL: serverURL,
                remotePath: blobPath,
                username: username,
                password: password,
                directories: directories,
                validateConfiguration: validateConfiguration,
                session: session
            )
            recordTag(try await verifyBlob(blobPath, digest: lower), for: lower)
            pushStats.uploadedBlobCount += 1
        }
        if !batch.isEmpty {
            try await verifyBatch(batch)
            pushStats.skippedBlobCount += batch.count
        }

        var activeRevisions: [WebDAVRevisionRetention.Revision] = []
        var publishedBodyTags: [WebDAVRevisionKind: String] = [:]
        func putRevision(_ kind: WebDAVRevisionKind, digest: String, data: Data, aadContext: String) async throws -> Bool {
            try await validateConfiguration()
            let path = "\(root)/\(kind.fileName(digest: digest))"
            let identity = partitioned.revisionIDs[kind]
            if let predecessor, predecessor.manifest.usesRevisionPaths == true, kind.digest(in: predecessor.manifest) == digest {
                let existing = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: path, username: username, password: password, session: session
                )
                if existing.exists {
                    let (sealed, observed) = try await readBack(path)
                    guard let bytes = try? FugueV2Crypto.openAndDecompress(sealed, using: key, aadContext: aadContext, maxBytes: data.count),
                          FugueV2Crypto.sha256Hex(of: bytes) == digest else { throw WebDAVSyncError.unverifiedPublication }
                    let observedTag = observed.exactStrongETag
                    if let identity {
                        // Keep the tag from the body's own upload, never adopt an unrelated replacement.
                        let recorded = predecessor.retention?.active.first { $0.kind == kind && $0.digest == digest }
                        activeRevisions.append(.init(kind: kind, digest: digest, identity: identity, etag: recorded?.etag))
                        publishedBodyTags[kind] = observedTag == recorded?.etag ? observedTag : nil
                    } else {
                        publishedBodyTags[kind] = observedTag
                    }
                    return false
                }
            }
            try await validateConfiguration()
            let encrypted = try FugueV2Crypto.compressAndSeal(data, using: key, aadContext: aadContext)
            let uploaded = try await WebDAVSyncService.uploadRawData(
                encrypted, contentType: "application/octet-stream", serverURL: serverURL, remotePath: path,
                username: username, password: password, ifNoneMatchStar: identity != nil, directories: directories,
                validateConfiguration: validateConfiguration, session: session
            )
            let (stored, observed) = try await readBack(path, maxBytes: encrypted.count)
            guard stored == encrypted else { throw WebDAVSyncError.unverifiedPublication }
            let verifiedTag = observed.exactStrongETag == uploaded.exactStrongETag ? observed.exactStrongETag : nil
            publishedBodyTags[kind] = verifiedTag
            if let identity {
                activeRevisions.append(.init(kind: kind, digest: digest, identity: identity, etag: verifiedTag))
            }
            return true
        }

        // 2. Reuse an unchanged body only while it is referenced by the predecessor.
        if let coldData = partitioned.coldData, let digest = partitioned.manifest.coldRevisionDigest {
            pushStats.uploadedColdArchive = try await putRevision(.cold, digest: digest, data: coldData, aadContext: "cold-archive")
        }
        pushStats.uploadedHotState = try await putRevision(.hot, digest: partitioned.manifest.hotRevisionDigest,
                                                           data: partitioned.hotData, aadContext: "hot-state")

        // 3. Commit the manifest before any deletion. Its encrypted history only covers known bodies.
        var committedManifest = partitioned.manifest
        committedManifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        committedManifest.usesRevisionPaths = true
        committedManifest.usesKeyedBlobNames = true

        let scope = try retentionScope(serverURL: serverURL, manifestPath: manifestPath, username: username)
        let previousRetention = remoteInfo?.retention ?? WebDAVRevisionRetention(scope: scope, active: [], retired: [])
        let serverDate = predecessor?.metadata.serverDate
        var retention = previousRetention.observingRetirements(on: serverDate)
            .advancing(to: committedManifest, active: activeRevisions, canRetirePrevious: predecessor != nil)
        retention.verifiedBlobTags = nextTags.isEmpty ? nil : nextTags
        let candidates = await prepareRevisionCleanup(
            &retention, serverDate: serverDate, serverURL: serverURL, root: root, username: username, password: password,
            validateConfiguration: validateConfiguration, session: session
        )
        let lineage = WebDAVSnapshotLineage.successor(of: remoteInfo?.snapshotLineage, localCheckpoint: localCheckpoint)
        let manifestEnc = try FugueV2Crypto.compressAndSeal(
            try encoder.encode(WebDAVManifestDocument(manifest: committedManifest, revisionRetention: retention, snapshotLineage: lineage)),
            using: key,
            aadContext: "revisioned-manifest"
        )
        let tempManifestURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-v2-manifest-\(UUID().uuidString).enc")
        try manifestEnc.write(to: tempManifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: tempManifestURL) }

        try await validateConfiguration()
        _ = try await WebDAVSyncService.uploadRawFile(
            tempManifestURL,
            contentType: "application/octet-stream",
            serverURL: serverURL,
            remotePath: manifestPath,
            username: username,
            password: password,
            ifMatchETag: (!overwriteUnconditionally && expectedManifestMeta.exists) ? expectedManifestMeta.etag : nil,
            ifUnmodifiedSince: (!overwriteUnconditionally && expectedManifestMeta.exists) ? expectedManifestMeta.lastModified : nil,
            ifNoneMatchStar: !overwriteUnconditionally && !expectedManifestMeta.exists,
            writeLock: writeLock,
            directories: directories,
            validateConfiguration: validateConfiguration,
            session: session
        )
        let (storedManifest, putMeta) = try await readBack(manifestPath, maxBytes: manifestEnc.count)
        guard storedManifest == manifestEnc else { throw WebDAVSyncError.unverifiedPublication }
        let (storedKDF, _) = try await readBack(kdfPath, maxBytes: 4096)
        guard (try? JSONDecoder().decode(FugueV2KDFDocument.self, from: storedKDF)) == expectedKDF else {
            throw WebDAVSyncError.unverifiedPublication
        }
        pushStats.uploadedManifest = true
        if putMeta.exactStrongETag != predecessor?.metadata.exactStrongETag {
            await reclaimRetiredRevisions(
                candidates, after: putMeta, manifest: committedManifest, publishedBodyTags: publishedBodyTags,
                serverURL: serverURL, root: root, username: username, password: password,
                validateConfiguration: validateConfiguration, session: session
            )
        }
        return (putMeta, committedManifest, pushStats, lineage.id)
    }

    static func validateSnapshot(_ lineage: WebDAVSnapshotLineage?, exists: Bool, checkpoint: UUID?) throws {
        if let checkpoint {
            guard exists, lineage?.includes(checkpoint) == true else { throw WebDAVSyncError.snapshotRollback }
        } else if exists {
            throw WebDAVSyncError.snapshotTrustRequired
        }
    }

    private static func prepareRevisionCleanup(
        _ retention: inout WebDAVRevisionRetention, serverDate: Date?, serverURL: String, root: String,
        username: String, password: String, validateConfiguration: @MainActor @Sendable () throws -> Void,
        session: URLSession?
    ) async -> [WebDAVRevisionRetention.Retired] {
        var matching: [WebDAVRevisionRetention.Retired] = []
        for candidate in retention.candidates(on: serverDate) {
            do {
                try await validateConfiguration()
                let file = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: "\(root)/\(candidate.revision.fileName)", username: username,
                    password: password, timeout: 5, session: session
                )
                guard !file.wasRedirected else { break }
                if !file.exists || (WebDAVSyncService.isStrongETag(file.etag) && file.etag != candidate.revision.etag) {
                    // Already cleaned up, or replaced with other bytes. Never claim that new object.
                    retention.retired.removeAll { $0.revision.fileName == candidate.revision.fileName }
                } else if file.etag == candidate.revision.etag {
                    matching.append(candidate)
                }
            } catch {
                break // Housekeeping must not prevent an ordinary sync from publishing.
            }
        }
        return matching
    }

    private static func reclaimRetiredRevisions(
        _ candidates: [WebDAVRevisionRetention.Retired], after publication: WebDAVRemoteMetadata,
        manifest: FugueV2Manifest, publishedBodyTags: [WebDAVRevisionKind: String], serverURL: String, root: String,
        username: String, password: String, validateConfiguration: @MainActor @Sendable () throws -> Void,
        session: URLSession?
    ) async {
        guard let first = candidates.first, let etag = publication.exactStrongETag else { return }
        do {
            for kind in WebDAVRevisionKind.allCases {
                guard let digest = kind.digest(in: manifest) else { continue }
                guard let expectedTag = publishedBodyTags[kind] else { return }
                try await validateConfiguration()
                let live = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: "\(root)/\(kind.fileName(digest: digest))", username: username,
                    password: password, timeout: 5, session: session
                )
                guard live.exactStrongETag == expectedTag else { return }
            }
            try await validateConfiguration()
            // Do not read this from the PUT request clock or from the local device. A fresh
            // HEAD verifies both the just-published representation and the server's grace period.
            let current = try await WebDAVSyncService.fetchRemoteMetadata(
                serverURL: serverURL, remotePath: "\(root)/\(FugueV2Constants.manifestEncryptedFileName)", username: username,
                password: password, timeout: 5, session: session
            )
            guard current.exactStrongETag == etag, let now = current.serverDate else { return }
            try await validateConfiguration()
            guard try await WebDAVSyncService.verifiesRetirementPrecondition(
                first.revision, serverURL: serverURL, root: root, username: username, password: password,
                manifestETag: etag, session: session
            ) else { return }
            for candidate in candidates {
                guard let observed = candidate.observedInactiveAt,
                      now.timeIntervalSince(observed) >= WebDAVRevisionRetention.minimumRetirementAge,
                      candidate.revision.kind.digest(in: manifest) != candidate.revision.digest else { continue }
                try await validateConfiguration()
                try await WebDAVSyncService.deleteRetiredRevision(
                    candidate.revision, serverURL: serverURL, root: root, username: username, password: password,
                    manifestETag: etag, session: session
                )
            }
        } catch {
            // The published snapshot is independent of cleanup. Retry from the next authenticated manifest.
        }
    }

    static func pull(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        cachedColdDigest: String? = nil,
        cachedColdPlainData: Data? = nil,
        coldCache: WebDAVColdArchiveCache? = nil,
        casStore: CASBlobStore = .shared,
        validateSnapshot: @MainActor @Sendable (WebDAVSnapshotLineage?) throws -> Void = { _ in },
        session: URLSession? = nil
    ) async throws -> FugueV2SyncPullResult {
        func currentManifest() async throws -> RemoteManifest {
            guard let fetched = try await fetchManifest(
                serverURL: serverURL, remotePath: remotePath, username: username, password: password,
                passphrase: passphrase, session: session
            ) else { throw WebDAVSyncError.remoteNotFound }
            return fetched
        }

        func read(_ fetched: RemoteManifest) async throws -> FugueV2SyncPullResult {
            try await validateSnapshot(fetched.snapshotLineage)
            return try await readSnapshot(fetched, serverURL: serverURL, root: v2DirectoryPath(from: remotePath),
                                   username: username, password: password, cachedColdDigest: cachedColdDigest,
                                   cachedColdPlainData: cachedColdPlainData, coldCache: coldCache, casStore: casStore, session: session)
        }

        let fetched = try await currentManifest()
        do {
            return try await read(fetched)
        } catch let missing as MissingRevision {
            // A suspended reader can outlive the grace period. Restart from a single new
            // authenticated snapshot instead of mixing bodies across different manifests.
            let latest = try await currentManifest()
            guard missing.kind.digest(in: latest.manifest) != missing.kind.digest(in: fetched.manifest)
                    || latest.manifest.usesRevisionPaths != fetched.manifest.usesRevisionPaths else {
                throw WebDAVSyncError.remoteNotFound
            }
            do { return try await read(latest) }
            catch is MissingRevision { throw WebDAVSyncError.remoteNotFound }
        }
    }

    private struct MissingRevision: Error {
        let kind: WebDAVRevisionKind
    }

    private static func readSnapshot(
        _ fetched: RemoteManifest, serverURL: String, root: String, username: String, password: String,
        cachedColdDigest: String?, cachedColdPlainData: Data?, coldCache: WebDAVColdArchiveCache?,
        casStore: CASBlobStore, session: URLSession?
    ) async throws -> FugueV2SyncPullResult {
        let versioned = fetched.manifest.usesRevisionPaths == true
        func downloadRevision(_ kind: WebDAVRevisionKind, digest: String, legacyName: String) async throws -> Data {
            let name = versioned ? kind.fileName(digest: digest) : legacyName
            do {
                let (data, _) = try await WebDAVSyncService.downloadRawData(
                    serverURL: serverURL, remotePath: "\(root)/\(name)", username: username, password: password, session: session
                )
                return data
            } catch WebDAVSyncError.remoteNotFound where versioned {
                throw MissingRevision(kind: kind)
            }
        }

        let hotEnc = try await downloadRevision(.hot, digest: fetched.manifest.hotRevisionDigest,
                                                legacyName: FugueV2Constants.hotStateEncryptedFileName)
        let hotRaw = try FugueV2Crypto.openAndDecompress(hotEnc, using: fetched.key, aadContext: "hot-state")

        let coldRaw: Data?
        var reusedCold = false
        if let remoteColdDigest = fetched.manifest.coldRevisionDigest {
            let maxBytes = FugueV2Constants.maximumArchiveBytes - hotRaw.count
            let scope = try retentionScope(serverURL: serverURL, manifestPath: "\(root)/\(FugueV2Constants.manifestEncryptedFileName)", username: username)
            if let cachedColdDigest, cachedColdDigest == remoteColdDigest, let cachedColdPlainData,
               cachedColdPlainData.count <= maxBytes, FugueV2Crypto.sha256Hex(of: cachedColdPlainData) == remoteColdDigest {
                coldRaw = cachedColdPlainData
                reusedCold = true
            } else if let cached = coldCache?.read(scope: scope, digest: remoteColdDigest, key: fetched.key, limit: maxBytes) {
                coldRaw = cached
                reusedCold = true
            } else {
                let coldEnc = try await downloadRevision(.cold, digest: remoteColdDigest,
                                                         legacyName: FugueV2Constants.coldArchiveEncryptedFileName)
                let bytes = try FugueV2Crypto.openAndDecompress(coldEnc, using: fetched.key, aadContext: "cold-archive", maxBytes: maxBytes)
                guard FugueV2Crypto.sha256Hex(of: bytes) == remoteColdDigest else { throw FugueV2CryptoError.invalidManifest }
                coldCache?.store(coldEnc, scope: scope, digest: remoteColdDigest)
                coldRaw = bytes
            }
        } else {
            coldRaw = nil
        }

        var payload = try FugueV2Packager.assembleFullPayload(
            hotData: hotRaw, coldData: coldRaw, manifest: fetched.manifest, loadChapters: false, casStore: casStore
        )
        let referenced = FugueV2Packager.referencedDigests(in: payload.archive, drafts: payload.drafts)
        // State is decoded in memory under the archive limit. WebDAV publishes CAS objects
        // as separate bounded requests, so a library can legitimately span many such requests.
        var downloadedDigests: [String] = []
        var largestStagedBlob = 0
        let pending = BackupBlobStaging()
        for digest in referenced {
            try Task.checkCancellation()
            let lower = digest.lowercased()
            let localFile = try casStore.fileURL(forDigest: lower)
            if let size = try? localFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size <= BackupService.maximumFileBytes, try casStore.retainVerifiedBlob(digest: lower) {
                continue
            }
            let name = FugueV2Crypto.blobFileName(lower, key: fetched.key, keyed: fetched.manifest.usesKeyedBlobNames == true)
            let (encBlob, metadata) = try await WebDAVSyncService.downloadRawData(
                serverURL: serverURL,
                remotePath: "\(root)/\(FugueV2Constants.blobsDirectoryName)/\(name)",
                username: username,
                password: password,
                maxBytes: BackupService.maximumFileBytes, session: session
            )
            guard !metadata.wasRedirected else { throw WebDAVSyncError.unverifiedPublication }
            let raw = try FugueV2Crypto.openBlob(encBlob, digest: lower, using: fetched.key)
            guard FugueV2Crypto.sha256Hex(of: raw) == lower else {
                throw EncryptedBackupError.wrongPasswordOrCorrupted
            }
            // Each staged object is released after installation. Leave room for the one
            // additional copy required by the CAS atomic write during that pass.
            largestStagedBlob = max(largestStagedBlob, raw.count)
            if let free = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
               free < raw.count + largestStagedBlob { throw CocoaError(.fileWriteOutOfSpace) }
            try pending.store.restoreData(raw, digest: lower)
            downloadedDigests.append(lower)
        }
        for digest in downloadedDigests {
            try Task.checkCancellation()
            guard let bytes = pending.store.loadData(forDigest: digest) else { throw BackupError.unrecognizedFormat }
            try casStore.restoreData(bytes, digest: digest)
            try FileManager.default.removeItem(at: pending.store.fileURL(forDigest: digest))
        }

        try FugueV2Packager.loadBookChapters(in: &payload.archive, from: casStore)
        return FugueV2SyncPullResult(
            payload: payload,
            manifest: fetched.manifest,
            manifestMetadata: fetched.metadata,
            downloadedBlobCount: downloadedDigests.count,
            reusedCachedColdArchive: reusedCold,
            snapshotLineage: fetched.snapshotLineage
        )
    }
}

// MARK: - Background CAS Garbage Collection

@ModelActor
private actor CASDigestScanner {
    func collectReferencedDigests() throws -> Set<String> {
        var digests = Set<String>()
        guard PersistenceController.canCommitUserData(in: modelContext),
              modelContainer.schema.entities.contains(where: { $0.name == "ChatMessage" }),
              modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) else {
            throw CocoaError(.fileReadUnknown)
        }
        for config in modelContainer.configurations where !config.isStoredInMemoryOnly {
            let directory = config.url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard !files.contains(where: { $0.hasPrefix("StoreBackup-") || $0.hasSuffix(".archive-in-progress") }) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        do {
            var committed = FetchDescriptor<ChatMessage>()
            committed.includePendingChanges = false
            try modelContext.enumerate(committed, batchSize: 128) { msg in
                try Task.checkCancellation()
                let attachments = msg.attachmentsData.isEmpty ? [] : try JSONDecoder().decode([MessageAttachment].self, from: msg.attachmentsData)
                for attachment in attachments {
                    digests.formUnion(attachment.referencedCASDigests())
                }
                if let data = msg.assistanceMetadataData, !data.isEmpty {
                    let meta = try JSONDecoder().decode(AssistanceMetadata.self, from: data)
                    for rev in meta.revisions {
                        for att in rev.attachments {
                            digests.formUnion(att.referencedCASDigests())
                        }
                    }
                    for dec in meta.arenaDecisions ?? [] {
                        for ans in dec.answers {
                            for att in ans.attachments {
                                digests.formUnion(att.referencedCASDigests())
                            }
                        }
                    }
                }
            }
        }
        do {
            var committed = FetchDescriptor<BookVolume>()
            committed.includePendingChanges = false
            try modelContext.enumerate(committed, batchSize: 64) { book in
                try Task.checkCancellation()
                if let manifest = book.chapterManifestData, !manifest.isEmpty {
                    let chapters = try JSONDecoder().decode([BookChapterMeta].self, from: manifest)
                    digests.formUnion(chapters.map { $0.blobDigest.lowercased() })
                }
            }
        }
        return digests
    }
}

actor ForegroundCASMaintenance {
    static let shared = ForegroundCASMaintenance()
    private var running = Set<ObjectIdentifier>()
    private weak var completedContainer: ModelContainer?
    private var lastSuccess = Date.distantPast

    func runIfNeeded(in container: ModelContainer, now: Date = Date(),
                     sweep: @Sendable (ModelContainer) async -> Bool = { container in
                         await CASMaintenanceCoordinator.sweepIfComplete(in: container) != nil
                     }) async {
        let id = ObjectIdentifier(container)
        if completedContainer === container, now >= lastSuccess, now.timeIntervalSince(lastSuccess) < 24 * 3600 { return }
        guard running.insert(id).inserted else { return }
        defer { running.remove(id) }
        if await sweep(container) {
            completedContainer = container
            lastSuccess = now
        }
    }
}

enum CASMaintenanceCoordinator {
    @discardableResult
    static func sweepOrphans(
        in container: ModelContainer,
        draftDirectory: URL? = nil,
        casStore: CASBlobStore = .shared,
        gracePeriod: TimeInterval = 86_400
    ) async -> CASGarbageCollectionReport {
        await sweepIfComplete(in: container, draftDirectory: draftDirectory, casStore: casStore, gracePeriod: gracePeriod)
            ?? CASGarbageCollectionReport(scannedCount: 0, deletedCount: 0, reclaimedBytes: 0)
    }

    fileprivate static func sweepIfComplete(
        in container: ModelContainer, draftDirectory: URL? = nil, casStore: CASBlobStore = .shared,
        gracePeriod: TimeInterval = 86_400
    ) async -> CASGarbageCollectionReport? {
        let scanStarted = Date()
        let scanner = CASDigestScanner(modelContainer: container)
        do {
            var referenced = try await scanner.collectReferencedDigests()
            let target = draftDirectory ?? URL.applicationSupportDirectory.appendingPathComponent("Drafts")
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                files = []
            }
            for file in files where file.pathExtension == "json" {
                try Task.checkCancellation()
                let draft = try JSONDecoder().decode(ChatDraft.self, from: Data(contentsOf: file))
                for attachment in draft.attachments { referenced.formUnion(attachment.referencedCASDigests()) }
            }
            let libraryDigests = try await MainActor.run {
                try BlindLibrary.read().flatMap { $0.attachments.flatMap { $0.referencedCASDigests() } }
            }
            referenced.formUnion(libraryDigests)
            try Task.checkCancellation()
            return casStore.sweepOrphans(referencedDigests: referenced, gracePeriod: gracePeriod, now: scanStarted)
        } catch {
            return nil
        }
    }
}
