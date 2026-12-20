import CryptoKit
import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import SwiftData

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

        func absorb(_ attachment: MessageAttachment) throws -> MessageAttachment {
            let ext = try attachment.externalized(into: casStore)
            referenced.formUnion(ext.referencedCASDigests())
            return ext
        }

        for ci in archive.conversations.indices {
            for mi in archive.conversations[ci].messages.indices {
                archive.conversations[ci].messages[mi].attachments = try archive.conversations[ci].messages[mi].attachments.map(absorb)
                if var meta = archive.conversations[ci].messages[mi].assistanceMetadata {
                    for ri in meta.revisions.indices {
                        meta.revisions[ri].attachments = try meta.revisions[ri].attachments.map(absorb)
                    }
                    if var decisions = meta.arenaDecisions {
                        for di in decisions.indices {
                            for ai in decisions[di].answers.indices {
                                decisions[di].answers[ai].attachments = try decisions[di].answers[ai].attachments.map(absorb)
                            }
                        }
                        meta.arenaDecisions = decisions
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
                            _ = try casStore.storeText(books[bi].chapters[meta.index].text)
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
                blindCases[i].attachments = try blindCases[i].attachments.map(absorb)
            }
            archive.blindCases = blindCases
        }

        if var draftMap = drafts {
            for id in draftMap.keys {
                if var d = draftMap[id], !d.attachments.isEmpty {
                    d.attachments = try d.attachments.map(absorb)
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
        var mutableDrafts = isEncrypted ? fullPayload.drafts : nil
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
            restorations: mutableArchive.restorations,
            englishCoach: mutableArchive.englishCoach,
            annotations: mutableArchive.annotations,
            workspaceDocuments: mutableArchive.workspaceDocuments,
            standaloneProjects: mutableArchive.standaloneProjects,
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
        try validateShape(hotData: hotJSON, coldData: coldJSON)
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
              Set(manifest.knownBlobDigests).count == manifest.knownBlobDigests.count,
              manifest.blobPlainSizes.map({ sizes in
                  sizes.count == manifest.knownBlobDigests.count && sizes.allSatisfy { $0 >= 0 && $0 <= BackupService.maximumFileBytes - 28 }
              }) ?? true else {
            throw FugueV2CryptoError.invalidManifest
        }
    }

    // The writer must accept the same aggregate record and revision limits as the reader.
    private static func validateShape(hotData: Data, coldData: Data?) throws {
        let decoder = makeDecoder()
        decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.hot
        let hotShape = try decoder.decode(BackupService.JSONImportShape.self, from: hotData)
        if let coldData, !coldData.isEmpty {
            decoder.userInfo[BackupJSONImportShape.shapeKey] = BackupJSONImportShape.Shape.cold
            let coldShape = try decoder.decode(BackupService.JSONImportShape.self, from: coldData)
            guard hotShape.recordsUsed + coldShape.recordsUsed <= BackupService.maximumJSONImportRecords,
                  hotShape.revisionsUsed + coldShape.revisionsUsed <= BackupService.maximumArchiveRevisions else {
                throw BackupError.fileTooLarge
            }
        }
    }

    static func assembleFullPayload(
        hotData: Data,
        coldData: Data?,
        manifest: FugueV2Manifest? = nil,
        loadChapters: Bool = true,
        retainChapters: Bool = true,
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
        try validateShape(hotData: hotData, coldData: coldData)
        var hot = try decoder.decode(FugueV2HotStatePayload.self, from: hotData)
        if manifest?.isEncrypted != true {
            hot.providerSecrets = nil
            hot.tavilyAPIKey = nil
            hot.extraSearchSecrets = nil
            hot.searxngBaseURL = nil
            hot.mcpBearerTokens = nil
            hot.drafts = nil
        }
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
            restorations: hot.restorations,
            englishCoach: hot.englishCoach,
            annotations: hot.annotations,
            workspaceDocuments: hot.workspaceDocuments,
            standaloneProjects: hot.standaloneProjects,
            memoryCollections: hot.memoryCollections,
            friendMemories: hot.friendMemories,
            blindCases: hot.blindCases,
            capabilityProbes: hot.capabilityProbes,
            mcpServers: hot.mcpServers
        )
        if manifest?.isEncrypted != true { archive.removePrivateSubscriptionURLs() }
        if let manifest {
            let hotIDs = hot.hotConversations.map(\.id)
            let coldIDs = conversations.dropFirst(hotIDs.count).map(\.id)
            guard hotIDs == manifest.hotConversationIDs, coldIDs == manifest.coldConversationIDs,
                  referencedDigests(in: archive, drafts: hot.drafts).isSubset(of: Set(manifest.knownBlobDigests)) else {
                throw FugueV2CryptoError.invalidManifest
            }
        }
        if loadChapters { try loadBookChapters(in: &archive, from: casStore, retainText: retainChapters) }
        return EncryptedBackupService.FullPayload(
            archive: archive,
            providerSecrets: hot.providerSecrets ?? [],
            tavilyAPIKey: hot.tavilyAPIKey ?? "",
            extraSearchSecrets: hot.extraSearchSecrets,
            searxngBaseURL: hot.searxngBaseURL,
            mcpBearerTokens: hot.mcpBearerTokens,
            drafts: hot.drafts
        )
    }

    static func loadBookChapters(in archive: inout BackupArchive, from casStore: CASBlobStore, retainText: Bool = true) throws {
        guard var books = archive.books else { return }
        var remaining = FugueV2Constants.maximumArchiveBytes
        for i in books.indices where books[i].chapters.isEmpty {
            let chapters = books[i].chapterManifest ?? []
            guard chapters.count <= BookManuscript.maximumChapters else { throw BackupError.fileTooLarge }
            var bookRemaining = BookManuscript.maximumTextBytes
            for chapter in chapters {
                try Task.checkCancellation()
                let url = try casStore.fileURL(forDigest: chapter.blobDigest)
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= remaining, size <= bookRemaining else { throw BackupError.fileTooLarge }
                remaining -= size
                bookRemaining -= size
                guard let text = casStore.loadText(forDigest: chapter.blobDigest) else { throw BackupError.unrecognizedFormat }
                if retainText { books[i].chapters.append(BookChapter(title: chapter.title, text: text)) }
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
        try Task.checkCancellation()
        let isEncrypted = password != nil
        if let password, !FugueV2Crypto.isValidExportPassword(password) {
            throw EncryptedBackupError.emptyPassword
        }

        let partitioned = try partitionPayload(fullPayload, isEncrypted: isEncrypted, casStore: casStore)
        let encoder = makeEncoder()
        let stagingURL = outputURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        let writer = try ZIPFoundationContainerWriter(creatingAt: stagingURL)
        if !isEncrypted {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: stagingURL.path)
        }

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
                    try FugueV2LocalBackupBlob.write(digest, from: casStore, to: writer, using: key)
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
        try Task.checkCancellation()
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
        casStore: CASBlobStore = .shared,
        retainChapters: Bool = true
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

        guard password == nil || kdf.isEncrypted else { throw EncryptedBackupError.invalidEnvelope }
        if kdf.isEncrypted {
            guard kdf.algorithm == FugueV2Constants.kdfAlgorithm else { throw EncryptedBackupError.invalidEnvelope }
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
                    try FugueV2LocalBackupBlob.restore(digest, keyedName: manifest.usesKeyedBlobNames == true,
                                                       from: reader, to: casStore, using: key)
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
            return try assembleFullPayload(hotData: hotRaw, coldData: coldRaw, manifest: manifest, retainChapters: retainChapters, casStore: casStore)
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
            return try assembleFullPayload(hotData: hotData, coldData: coldData, manifest: manifest, retainChapters: retainChapters, casStore: casStore)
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
