import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - V2 Hot / Cold Payloads

struct FugueV2HotStatePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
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
    var providerSecrets: [EncryptedBackupService.ProviderSecretBundle]?
    var tavilyAPIKey: String?
    var drafts: [UUID: ChatDraft]?
}

struct FugueV2ColdArchivePayload: Codable {
    var formatVersion: Int = FugueV2Constants.formatVersion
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
}

// MARK: - Partitioning & Digest Helpers

/// Owns verified import files for the life of a recovery preview.
final class BackupBlobStaging: Sendable {
    let store = CASBlobStore(rootDirectory: FileManager.default.temporaryDirectory
        .appendingPathComponent("fugue-preview-" + UUID().uuidString, isDirectory: true))

    deinit { try? FileManager.default.removeItem(at: store.rootDirectory) }

    func commit(archive: BackupArchive, drafts: [UUID: ChatDraft]?, to destination: CASBlobStore = .shared) throws {
        for digest in FugueV2Packager.referencedDigests(in: archive, drafts: drafts) {
            guard let bytes = store.loadData(forDigest: digest),
                  FugueV2Crypto.sha256Hex(of: bytes) == digest else { throw BackupError.unrecognizedFormat }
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
        casStore: CASBlobStore = .shared
    ) throws -> (
        manifest: FugueV2Manifest,
        hotData: Data,
        coldData: Data?,
        blobDigests: [String]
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

        let hotState = FugueV2HotStatePayload(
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
            providerSecrets: isEncrypted ? fullPayload.providerSecrets : nil,
            tavilyAPIKey: isEncrypted ? fullPayload.tavilyAPIKey : nil,
            drafts: isEncrypted ? mutableDrafts : nil
        )

        let encoder = makeEncoder()
        let hotJSON = try encoder.encode(hotState)
        let hotDigest = FugueV2Crypto.sha256Hex(of: hotJSON)

        let coldJSON: Data?
        let coldDigest: String?
        if coldConvs.isEmpty {
            coldJSON = nil
            coldDigest = nil
        } else {
            let coldPayload = FugueV2ColdArchivePayload(
                formatVersion: FugueV2Constants.formatVersion,
                conversations: coldConvs
            )
            let encodedCold = try encoder.encode(coldPayload)
            coldJSON = encodedCold
            coldDigest = FugueV2Crypto.sha256Hex(of: encodedCold)
        }

        guard hotJSON.count <= FugueV2Constants.maximumArchiveBytes - (coldJSON?.count ?? 0) else {
            throw BackupError.fileTooLarge
        }
        let sortedDigests = digests.sorted()
        let manifest = FugueV2Manifest(
            formatVersion: FugueV2Constants.formatVersion,
            exportedAt: mutableArchive.exportedAt,
            appVersion: mutableArchive.appVersion,
            deviceID: isEncrypted ? deviceID : UUID().uuidString,
            hotRevisionDigest: hotDigest,
            coldRevisionDigest: coldDigest,
            knownBlobDigests: sortedDigests,
            hotConversationIDs: hotConvs.map(\.id),
            coldConversationIDs: coldConvs.map(\.id),
            isEncrypted: isEncrypted
        )

        return (manifest, hotJSON, coldJSON, sortedDigests)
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
            for chapter in book.chapterManifest ?? [] { digests.insert(chapter.blobDigest.lowercased()) }
        }
        if let drafts { for draft in drafts.values { collect(draft.attachments) } }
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
            friendMemories: hot.friendMemories
        )
        if let manifest {
            let hotIDs = hot.hotConversations.map(\.id)
            let coldIDs = conversations.dropFirst(hotIDs.count).map(\.id)
            guard hotIDs == manifest.hotConversationIDs, coldIDs == manifest.coldConversationIDs,
                  referencedDigests(in: archive, drafts: hot.drafts).isSubset(of: Set(manifest.knownBlobDigests)) else {
                throw FugueV2CryptoError.invalidManifest
            }
        }
        if loadChapters, var books = archive.books {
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
        return EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: hot.providerSecrets ?? [],
            tavilyAPIKey: hot.tavilyAPIKey ?? "",
            drafts: hot.drafts
        )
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

enum FugueV2WebDAVSyncEngine {
    static func v2DirectoryPath(from configuredPath: String) -> String {
        let clean = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let last = clean.last else { return "Fugue/v2" }
        var segments = clean
        if last == "fugue-sync.enc.json" {
            segments.removeLast()
        } else if ["enc", "json", FugueV2Constants.backupFileExtension].contains((last as NSString).pathExtension.lowercased()) {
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
    ) async throws -> (kdf: FugueV2KDFDocument, key: SymmetricKey, manifest: FugueV2Manifest, metadata: WebDAVRemoteMetadata)? {
        let root = v2DirectoryPath(from: remotePath)
        let kdfPath = "\(root)/\(FugueV2Constants.kdfFileName)"
        let manifestPath = "\(root)/\(FugueV2Constants.manifestEncryptedFileName)"

        let kdfMeta = try await WebDAVSyncService.fetchRemoteMetadata(
            serverURL: serverURL,
            remotePath: kdfPath,
            username: username,
            password: password,
            session: session
        )
        guard kdfMeta.exists else { return nil }

        let (kdfData, _) = try await WebDAVSyncService.downloadRawData(
            serverURL: serverURL,
            remotePath: kdfPath,
            username: username,
            password: password,
            maxBytes: 4096, session: session
        )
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
        let manifestRaw = try FugueV2Crypto.openRemoteManifest(manifestEnc, using: key)
        let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestRaw)
        try FugueV2Packager.validateManifest(manifest, encrypted: true)
        return (kdf, key, manifest, manifestMeta)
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
        validateConfiguration: @MainActor @Sendable () throws -> Void = {},
        session: URLSession? = nil
    ) async throws -> (metadata: WebDAVRemoteMetadata, manifest: FugueV2Manifest, stats: FugueV2SyncPushStats) {
        try await validateConfiguration()
        let root = v2DirectoryPath(from: remotePath)
        let kdfPath = "\(root)/\(FugueV2Constants.kdfFileName)"
        let manifestPath = "\(root)/\(FugueV2Constants.manifestEncryptedFileName)"
        // Reuse remote KDF + manifest if available so already-uploaded immutable blobs and unchanged
        // cold archives remain decryptable under the exact same key and never get re-uploaded.
        let remoteInfo: (kdf: FugueV2KDFDocument, key: SymmetricKey, manifest: FugueV2Manifest, metadata: WebDAVRemoteMetadata)?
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

        let key: SymmetricKey
        if let existing = remoteInfo {
            key = existing.key
        } else {
            let salt = try FugueV2Crypto.randomSalt()
            let proposed = FugueV2KDFDocument(saltBase64: salt.base64EncodedString(), isEncrypted: true)
            let kdf: FugueV2KDFDocument
            do {
                try await validateConfiguration()
                _ = try await WebDAVSyncService.uploadRawData(
                    try encoder.encode(proposed), contentType: "application/json; charset=utf-8",
                    serverURL: serverURL, remotePath: kdfPath, username: username, password: password,
                    ifNoneMatchStar: true, session: session
                )
                kdf = proposed
            } catch WebDAVSyncError.preconditionFailed {
                // Another writer, or an interrupted first upload, already created this collection.
                let (data, _) = try await WebDAVSyncService.downloadRawData(
                    serverURL: serverURL, remotePath: kdfPath, username: username, password: password,
                    maxBytes: 4096, session: session
                )
                kdf = try JSONDecoder().decode(FugueV2KDFDocument.self, from: data)
            }
            guard kdf.formatVersion == FugueV2Constants.formatVersion, kdf.isEncrypted,
                  kdf.algorithm == FugueV2Constants.kdfAlgorithm,
                  let effectiveSalt = Data(base64Encoded: kdf.saltBase64) else { throw FugueV2CryptoError.invalidKDF }
            key = try FugueV2Crypto.deriveKey(password: passphrase, salt: effectiveSalt, iterations: kdf.iterations)
        }

        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore
        )
        let knownRemoteBlobs = Set(remoteInfo?.manifest.knownBlobDigests ?? [])
        let migrateNames = remoteInfo?.manifest.usesKeyedBlobNames != true
        var pushStats = FugueV2SyncPushStats()

        // 1. Upload only new immutable blobs.
        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            try await validateConfiguration()
            let lower = digest.lowercased()
            let name = FugueV2Crypto.blobFileName(lower, key: key, keyed: true)
            let blobPath = "\(root)/\(FugueV2Constants.blobsDirectoryName)/\(name)"
            if knownRemoteBlobs.contains(lower) && !migrateNames {
                let found = try await WebDAVSyncService.fetchRemoteMetadata(
                    serverURL: serverURL, remotePath: blobPath, username: username, password: password, session: session
                )
                if found.exists {
                    pushStats.skippedBlobCount += 1
                    continue
                }
            }
            guard let rawBlob = casStore.loadData(forDigest: lower), FugueV2Crypto.sha256Hex(of: rawBlob) == lower else {
                throw BackupError.unrecognizedFormat
            }
            let sealedBlob = try FugueV2Crypto.sealBlob(rawBlob, digest: lower, using: key)
            _ = try await WebDAVSyncService.uploadRawData(
                sealedBlob,
                contentType: "application/octet-stream",
                serverURL: serverURL,
                remotePath: blobPath,
                username: username,
                password: password,
                session: session
            )
            pushStats.uploadedBlobCount += 1
        }

        // 2. Upload cold archive only if membership/digest changed.
        if let coldData = partitioned.coldData,
           let digest = partitioned.manifest.coldRevisionDigest,
           remoteInfo?.manifest.usesRevisionPaths != true || digest != remoteInfo?.manifest.coldRevisionDigest {
            try await validateConfiguration()
            let coldPath = "\(root)/cold-\(digest).enc"
            let coldEnc = try FugueV2Crypto.compressAndSeal(coldData, using: key, aadContext: "cold-archive")
            _ = try await WebDAVSyncService.uploadRawData(
                coldEnc,
                contentType: "application/octet-stream",
                serverURL: serverURL,
                remotePath: coldPath,
                username: username,
                password: password,
                session: session
            )
            pushStats.uploadedColdArchive = true
        }

        // 3. Upload hot state.
        try await validateConfiguration()
        let hotPath = "\(root)/hot-\(partitioned.manifest.hotRevisionDigest).enc"
        let hotEnc = try FugueV2Crypto.compressAndSeal(partitioned.hotData, using: key, aadContext: "hot-state")
        _ = try await WebDAVSyncService.uploadRawData(
            hotEnc,
            contentType: "application/octet-stream",
            serverURL: serverURL,
            remotePath: hotPath,
            username: username,
            password: password,
            session: session
        )
        pushStats.uploadedHotState = true

        // 4. Commit manifest.enc last with optimistic lock / ETag check.
        var committedManifest = partitioned.manifest
        committedManifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        committedManifest.usesRevisionPaths = true
        committedManifest.usesKeyedBlobNames = true

        let manifestEnc = try FugueV2Crypto.compressAndSeal(
            try encoder.encode(committedManifest),
            using: key,
            aadContext: "revisioned-manifest"
        )
        let tempManifestURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-v2-manifest-\(UUID().uuidString).enc")
        try manifestEnc.write(to: tempManifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: tempManifestURL) }

        try await validateConfiguration()
        let putMeta = try await WebDAVSyncService.uploadRawFile(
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
            session: session
        )
        pushStats.uploadedManifest = true
        return (putMeta, committedManifest, pushStats)
    }

    static func pull(
        serverURL: String,
        remotePath: String,
        username: String,
        password: String,
        passphrase: String,
        cachedColdDigest: String? = nil,
        cachedColdPlainData: Data? = nil,
        casStore: CASBlobStore = .shared,
        session: URLSession? = nil
    ) async throws -> FugueV2SyncPullResult {
        guard let fetched = try await fetchManifest(
            serverURL: serverURL,
            remotePath: remotePath,
            username: username,
            password: password,
            passphrase: passphrase,
            session: session
        ) else {
            throw WebDAVSyncError.remoteNotFound
        }

        let root = v2DirectoryPath(from: remotePath)
        let versioned = fetched.manifest.usesRevisionPaths == true
        let hotFile = versioned ? "hot-\(fetched.manifest.hotRevisionDigest).enc" : FugueV2Constants.hotStateEncryptedFileName
        let hotPath = "\(root)/\(hotFile)"

        let (hotEnc, _) = try await WebDAVSyncService.downloadRawData(
            serverURL: serverURL,
            remotePath: hotPath,
            username: username,
            password: password,
            session: session
        )
        let hotRaw = try FugueV2Crypto.openAndDecompress(hotEnc, using: fetched.key, aadContext: "hot-state")

        let coldRaw: Data?
        var reusedCold = false
        if let remoteColdDigest = fetched.manifest.coldRevisionDigest {
            if let cachedColdDigest, cachedColdDigest == remoteColdDigest, let cachedColdPlainData {
                coldRaw = cachedColdPlainData
                reusedCold = true
            } else {
                let coldFile = versioned ? "cold-\(remoteColdDigest).enc" : FugueV2Constants.coldArchiveEncryptedFileName
                let coldPath = "\(root)/\(coldFile)"
                let (coldEnc, _) = try await WebDAVSyncService.downloadRawData(
                    serverURL: serverURL,
                    remotePath: coldPath,
                    username: username,
                    password: password,
                    session: session
                )
                coldRaw = try FugueV2Crypto.openAndDecompress(coldEnc, using: fetched.key, aadContext: "cold-archive",
                                                               maxBytes: FugueV2Constants.maximumArchiveBytes - hotRaw.count)
            }
        } else {
            coldRaw = nil
        }

        let index = try FugueV2Packager.assembleFullPayload(
            hotData: hotRaw, coldData: coldRaw, manifest: fetched.manifest, loadChapters: false, casStore: casStore
        )
        let referenced = FugueV2Packager.referencedDigests(in: index.archive, drafts: index.drafts)
        var downloadedBlobs = 0
        for digest in referenced {
            try Task.checkCancellation()
            let lower = digest.lowercased()
            if try casStore.retainVerifiedBlob(digest: lower) { continue }
            let name = FugueV2Crypto.blobFileName(lower, key: fetched.key, keyed: fetched.manifest.usesKeyedBlobNames == true)
            let (encBlob, _) = try await WebDAVSyncService.downloadRawData(
                serverURL: serverURL,
                remotePath: "\(root)/\(FugueV2Constants.blobsDirectoryName)/\(name)",
                username: username,
                password: password,
                session: session
            )
            let raw = try FugueV2Crypto.openBlob(encBlob, digest: lower, using: fetched.key)
            guard FugueV2Crypto.sha256Hex(of: raw) == lower else {
                throw EncryptedBackupError.wrongPasswordOrCorrupted
            }
            try casStore.restoreData(raw, digest: digest.lowercased())
            downloadedBlobs += 1
        }

        let payload = try FugueV2Packager.assembleFullPayload(
            hotData: hotRaw, coldData: coldRaw, manifest: fetched.manifest, casStore: casStore
        )
        return FugueV2SyncPullResult(
            payload: payload,
            manifest: fetched.manifest,
            manifestMetadata: fetched.metadata,
            downloadedBlobCount: downloadedBlobs,
            reusedCachedColdArchive: reusedCold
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
            let messages = try modelContext.fetch(FetchDescriptor<ChatMessage>())
            for msg in messages {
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
            let books = try modelContext.fetch(FetchDescriptor<BookVolume>())
            for book in books {
                if let manifest = book.chapterManifestData, !manifest.isEmpty {
                    let chapters = try JSONDecoder().decode([BookChapterMeta].self, from: manifest)
                    digests.formUnion(chapters.map { $0.blobDigest.lowercased() })
                }
            }
        }
        return digests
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
            return CASGarbageCollectionReport(scannedCount: 0, deletedCount: 0, reclaimedBytes: 0)
        }
    }
}
