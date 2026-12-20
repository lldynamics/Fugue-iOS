import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData

enum FugueV2WebDAVSyncEngine {
    struct RemoteManifest {
        let key: SymmetricKey
        let manifest: FugueV2Manifest
        let metadata: WebDAVRemoteMetadata
        let retention: WebDAVRevisionRetention?
        let snapshotLineage: FugueV2SnapshotLineage?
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
        validateConfiguration: @escaping @MainActor @Sendable () throws -> Void = {},
        session: URLSession? = nil
    ) async throws -> RemoteManifest? {
        let root = v2DirectoryPath(from: remotePath)
        let transport = WebDAVObjectTransport(
            serverURL: serverURL,
            root: root,
            username: username,
            password: password,
            session: session,
            validateRequest: validateConfiguration
        )
        return try await fetchManifest(transport: transport, passphrase: passphrase)
    }

    private static func fetchManifest(
        transport: WebDAVObjectTransport,
        passphrase: String
    ) async throws -> RemoteManifest? {
        let manifestPath = transport.fullPath(for: FugueV2Constants.manifestEncryptedFileName)
        let kdfData: Data
        do {
            let (data, meta) = try await transport.download(relativePath: FugueV2Constants.kdfFileName, maxBytes: 4096)
            guard !meta.wasRedirected else { throw CloudSyncError.unverifiedPublication }
            kdfData = data
        } catch WebDAVSyncError.remoteNotFound { return nil }
        let decoder = FugueV2SyncSupport.makeDecoder()
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        let salt = try FugueV2SyncSupport.validateKDF(
            kdf,
            allowedFormatVersions: FugueV2Constants.formatVersion...FugueV2Constants.formatVersion,
            requireMinimumSaltLength: false,
            invalidFormatError: WebDAVSyncError.notEncryptedBackup
        )
        let key = try FugueV2Crypto.deriveKey(password: passphrase, salt: salt, iterations: kdf.iterations)

        let (manifestEnc, manifestMeta) = try await transport.download(relativePath: FugueV2Constants.manifestEncryptedFileName)
        guard !manifestMeta.wasRedirected else { throw CloudSyncError.unverifiedPublication }
        let manifestRaw = try FugueV2Crypto.openRemoteManifest(manifestEnc, using: key)
        let document = try decoder.decode(FugueV2ManifestDocument.self, from: manifestRaw)
        try FugueV2Packager.validateManifest(document.manifest, encrypted: true)
        let scope = try retentionScope(serverURL: transport.serverURL, manifestPath: manifestPath, username: transport.username)
        let retention = !manifestMeta.wasRedirected && document.revisionRetention?.scope == scope
            ? document.revisionRetention : nil
        return RemoteManifest(key: key, manifest: document.manifest, metadata: manifestMeta, retention: retention,
                              snapshotLineage: document.snapshotLineage, kdf: kdf)
    }

    static func recoverInitialCheckpoint(
        serverURL: String, remotePath: String, username: String, password: String, passphrase: String,
        validateConfiguration: @escaping @MainActor @Sendable () throws -> Void, session: URLSession? = nil
    ) async throws -> UUID? {
        let proof = SyncInitializationProof(kind: "webdav", scope: try snapshotScope(
            serverURL: serverURL, remotePath: remotePath, username: username
        ))
        guard try proof.hasPendingPublication() else { return nil }
        let transport = WebDAVObjectTransport(serverURL: serverURL, root: v2DirectoryPath(from: remotePath),
                                              username: username, password: password, session: session,
                                              validateRequest: validateConfiguration)
        try await validateConfiguration()
        let (kdfData, kdfMeta) = try await transport.download(relativePath: FugueV2Constants.kdfFileName, maxBytes: 4096)
        try await validateConfiguration()
        guard !kdfMeta.wasRedirected else { throw CloudSyncError.unverifiedPublication }
        let decoder = FugueV2SyncSupport.makeDecoder()
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard try proof.matches(kdf) else { return nil }
        let (encrypted, manifestMeta) = try await transport.download(
            relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024
        )
        try await validateConfiguration()
        guard !manifestMeta.wasRedirected else { throw CloudSyncError.unverifiedPublication }
        guard let checkpoint = try proof.checkpoint(for: encrypted, kdf: kdf) else { return nil }
        let salt = try FugueV2SyncSupport.validateKDF(
            kdf, allowedFormatVersions: FugueV2Constants.formatVersion...FugueV2Constants.formatVersion,
            minimumIterations: FugueV2Constants.pbkdf2Iterations, requireMinimumSaltLength: false,
            invalidFormatError: WebDAVSyncError.notEncryptedBackup
        )
        let key = try FugueV2Crypto.deriveKey(password: passphrase, salt: salt, iterations: kdf.iterations)
        let plaintext = try FugueV2Crypto.openRemoteManifest(encrypted, using: key)
        let document = try decoder.decode(FugueV2ManifestDocument.self, from: plaintext)
        try FugueV2Packager.validateManifest(document.manifest, encrypted: true)
        guard document.snapshotLineage?.id == checkpoint else { return nil }
        try await validateConfiguration()
        return checkpoint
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
        session: URLSession? = nil,
        pushVerification: CloudSyncPushVerification = .strict
    ) async throws -> (metadata: WebDAVRemoteMetadata, manifest: FugueV2Manifest, stats: FugueV2SyncPushStats, checkpoint: UUID) {
        try await validateConfiguration()
        let directories = WebDAVSyncService.UploadDirectories()
        let transport = WebDAVObjectTransport(
            serverURL: serverURL,
            root: v2DirectoryPath(from: remotePath),
            username: username,
            password: password,
            session: session,
            directories: directories,
            validateRequest: validateConfiguration
        )
        let manifestPath = transport.fullPath(for: FugueV2Constants.manifestEncryptedFileName)
        // Reuse remote KDF + manifest if available so already-uploaded immutable blobs and unchanged
        // cold archives remain decryptable under the exact same key and never get re-uploaded.
        let remoteInfo: RemoteManifest?
        do {
            remoteInfo = try await fetchManifest(transport: transport, passphrase: passphrase)
        } catch WebDAVSyncError.remoteNotFound {
            remoteInfo = nil
        }
        if requireTrustedSnapshot && !overwriteUnconditionally {
            try FugueV2SnapshotLineage.validate(remoteInfo?.snapshotLineage, exists: remoteInfo != nil, checkpoint: localCheckpoint)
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

        let encoder = FugueV2SyncSupport.makeEncoder()
        let initializationProof = SyncInitializationProof(
            kind: "webdav", scope: try snapshotScope(serverURL: serverURL, remotePath: remotePath, username: username)
        )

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
            let proposed = try initializationProof.prepare(
                FugueV2KDFDocument(saltBase64: salt.base64EncodedString(), isEncrypted: true)
            )
            let kdf: FugueV2KDFDocument
            do {
                try await validateConfiguration()
                _ = try await transport.upload(
                    try encoder.encode(proposed),
                    contentType: "application/json; charset=utf-8",
                    relativePath: FugueV2Constants.kdfFileName,
                    ifNoneMatchStar: true,
                    validateConfiguration: validateConfiguration
                )
                let (stored, _) = try await readBack(FugueV2Constants.kdfFileName, maxBytes: 4096)
                guard (try? JSONDecoder().decode(FugueV2KDFDocument.self, from: stored)) == proposed else {
                    throw CloudSyncError.unverifiedPublication
                }
                kdf = proposed
            } catch WebDAVSyncError.preconditionFailed {
                // Only the exact KDF generated locally authorizes resuming initialization.
                let (stored, _) = try await readBack(FugueV2Constants.kdfFileName, maxBytes: 4096)
                guard let remote = try? JSONDecoder().decode(FugueV2KDFDocument.self, from: stored),
                      try initializationProof.matches(remote) else {
                    throw WebDAVSyncError.unverifiedInitialization
                }
                kdf = remote
            }
            let effectiveSalt = try FugueV2SyncSupport.validateKDF(
                kdf,
                allowedFormatVersions: FugueV2Constants.formatVersion...FugueV2Constants.formatVersion,
                minimumIterations: FugueV2Constants.pbkdf2Iterations,
                requireMinimumSaltLength: false,
                invalidFormatError: FugueV2CryptoError.invalidKDF
            )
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

        let canReuse = pushVerification.permitsReuse(checkpoint: localCheckpoint, lineage: predecessor?.snapshotLineage)
        let knownHere = migrateNames || overwriteUnconditionally ? [] : knownRemoteBlobs.intersection(partitioned.blobDigests)
        var nextTags: [String: String] = [:]
        func recordTag(_ tag: String?, for digest: String) {
            if let tag, tag.utf8.count <= 256, nextTags.count < 8192 { nextTags[digest] = tag }
        }
        func reuseListedBlob(_ digest: String, etag: String?) -> Bool {
            guard canReuse, knownHere.contains(digest), let priorTag = predecessor?.retention?.verifiedBlobTags?[digest],
                  WebDAVSyncService.isStrongETag(etag), priorTag == etag else { return false }
            recordTag(priorTag, for: digest)
            return true
        }
        var listed: [String: WebDAVBlobListing.File] = [:]
        if knownHere.count >= 8 {
            try await validateConfiguration()
            let names = Set(knownHere.map { FugueV2Crypto.blobFileName($0, key: key, keyed: true) })
            listed = try await transport.listedBlobs(directory: FugueV2Constants.blobsDirectoryName, wanted: names)
        }

        @Sendable func readBack(_ relPath: String, maxBytes: Int = BackupService.maximumFileBytes) async throws -> (Data, WebDAVRemoteMetadata) {
            try Task.checkCancellation()
            try await validateConfiguration()
            do {
                let (bytes, metadata) = try await transport.download(relativePath: relPath, maxBytes: maxBytes)
                try await validateConfiguration()
                guard !metadata.wasRedirected else { throw CloudSyncError.unverifiedPublication }
                return (bytes, metadata)
            } catch WebDAVSyncError.remoteNotFound {
                throw CloudSyncError.unverifiedPublication
            } catch WebDAVSyncError.payloadTooLarge {
                throw CloudSyncError.unverifiedPublication
            }
        }

        @Sendable func verifyBlob(_ relPath: String, digest: String, maxBytes: Int = BackupService.maximumFileBytes, uploaded: Data? = nil) async throws -> String? {
            let (sealed, metadata) = try await readBack(relPath, maxBytes: uploaded?.count ?? maxBytes)
            // Another client can publish the same content under a different nonce.
            if uploaded != sealed {
                do { _ = try FugueV2SyncSupport.openVerifiedBlob(sealed, digest: digest, key: key) }
                catch { throw CloudSyncError.unverifiedPublication }
            }
            return metadata.exactStrongETag
        }

        // Small, positively listed objects can be verified in batches. Uploads and large object
        // reads stay serial, so concurrent verification has a fixed response memory budget.
        let parallelBlobLimit = 2 * 1024 * 1024
        var smallVerifyCandidates: [(relPath: String, digest: String)] = []

        // 1. Verify reusable immutable blobs and repair confirmed gaps in the remote directory.
        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            try await validateConfiguration()
            let lower = digest.lowercased()
            let name = FugueV2Crypto.blobFileName(lower, key: key, keyed: true)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(name)"
            if let entry = listed[name] {
                if reuseListedBlob(lower, etag: entry.etag) {
                    pushStats.skippedBlobCount += 1
                    continue
                }
                if let localFile = try? casStore.fileURL(forDigest: lower),
                   let size = try? localFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size <= parallelBlobLimit {
                    smallVerifyCandidates.append((relPath, lower))
                    continue
                }
                recordTag(try await verifyBlob(relPath, digest: lower), for: lower)
                pushStats.skippedBlobCount += 1
                continue
            }
            if knownHere.contains(lower) {
                let found = try await transport.fetchMetadata(relativePath: relPath)
                if found.exists {
                    if found.wasRedirected || !reuseListedBlob(lower, etag: found.exactStrongETag) {
                        recordTag(try await verifyBlob(relPath, digest: lower), for: lower)
                    }
                    pushStats.skippedBlobCount += 1
                    continue
                }
            }
            let sealedBlob = try FugueV2SyncSupport.loadAndSealBlob(digest: lower, casStore: casStore, key: key)
            try await validateConfiguration()
            _ = try await transport.upload(
                sealedBlob,
                contentType: "application/octet-stream",
                relativePath: relPath,
                validateConfiguration: validateConfiguration
            )
            recordTag(try await verifyBlob(relPath, digest: lower, uploaded: sealedBlob), for: lower)
            pushStats.uploadedBlobCount += 1
        }
        if !smallVerifyCandidates.isEmpty {
            let verified = try await FugueV2SyncSupport.runBoundedConcurrency(smallVerifyCandidates, maxConcurrency: 4) { item in
                (item.digest, try await verifyBlob(item.relPath, digest: item.digest, maxBytes: parallelBlobLimit + 64))
            }
            for (digest, tag) in verified {
                recordTag(tag, for: digest)
            }
            pushStats.skippedBlobCount += smallVerifyCandidates.count
        }

        var activeRevisions: [WebDAVRevisionRetention.Revision] = []
        var publishedBodyTags: [WebDAVRevisionKind: String] = [:]
        func putRevision(_ kind: WebDAVRevisionKind, digest: String, data: Data, aadContext: String) async throws -> Bool {
            try await validateConfiguration()
            let relPath = kind.fileName(digest: digest)
            let identity = partitioned.revisionIDs[kind]
            if let predecessor, predecessor.manifest.usesRevisionPaths == true, kind.digest(in: predecessor.manifest) == digest {
                let existing = try await transport.fetchMetadata(relativePath: relPath)
                if existing.exists {
                    let recorded = predecessor.retention?.active.first { $0.kind == kind && $0.digest == digest }
                    if canReuse, kind == .cold, let originalTag = recorded?.etag, existing.exactStrongETag == originalTag {
                        if let identity {
                            activeRevisions.append(.init(kind: kind, digest: digest, identity: identity, etag: recorded?.etag))
                        }
                        return false
                    }
                    let (sealed, observed) = try await readBack(relPath)
                    guard let bytes = try? FugueV2Crypto.openAndDecompress(sealed, using: key, aadContext: aadContext, maxBytes: data.count),
                          FugueV2Crypto.sha256Hex(of: bytes) == digest else { throw CloudSyncError.unverifiedPublication }
                    let observedTag = observed.exactStrongETag
                    if let identity {
                        // Keep the tag from the body's own upload, never adopt an unrelated replacement.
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
            let uploaded = try await transport.upload(
                encrypted,
                contentType: "application/octet-stream",
                relativePath: relPath,
                ifNoneMatchStar: identity != nil,
                validateConfiguration: validateConfiguration
            )
            let (stored, observed) = try await readBack(relPath, maxBytes: encrypted.count)
            guard stored == encrypted else { throw CloudSyncError.unverifiedPublication }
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
        // Destructive maintenance requires a publication that verified the referenced bodies.
        let candidates = canReuse ? [] : await prepareRevisionCleanup(&retention, serverDate: serverDate, transport: transport, validateConfiguration: validateConfiguration)
        let lineage = FugueV2SnapshotLineage.successor(of: remoteInfo?.snapshotLineage, localCheckpoint: localCheckpoint)
        let manifestEnc = try FugueV2Crypto.compressAndSeal(
            try encoder.encode(FugueV2ManifestDocument(manifest: committedManifest, revisionRetention: retention, snapshotLineage: lineage)),
            using: key,
            aadContext: "revisioned-manifest"
        )

        try await validateConfiguration()
        if remoteInfo == nil && localCheckpoint == nil {
            try initializationProof.recordPublication(manifestEnc, kdf: expectedKDF, checkpoint: lineage.id)
        }
        do {
            _ = try await transport.upload(
                manifestEnc,
                contentType: "application/octet-stream",
                relativePath: FugueV2Constants.manifestEncryptedFileName,
                ifMatchETag: (!overwriteUnconditionally && expectedManifestMeta.exists) ? expectedManifestMeta.etag : nil,
                ifUnmodifiedSince: (!overwriteUnconditionally && expectedManifestMeta.exists) ? expectedManifestMeta.lastModified : nil,
                ifNoneMatchStar: !overwriteUnconditionally && !expectedManifestMeta.exists,
                writeLock: writeLock,
                validateConfiguration: validateConfiguration
            )
        } catch WebDAVSyncError.preconditionFailed {
            if remoteInfo == nil && localCheckpoint == nil {
                try? initializationProof.discardRejectedPublication(manifestEnc, kdf: expectedKDF, checkpoint: lineage.id)
            }
            throw WebDAVSyncError.preconditionFailed
        }
        let (storedManifest, putMeta) = try await readBack(FugueV2Constants.manifestEncryptedFileName, maxBytes: manifestEnc.count)
        guard storedManifest == manifestEnc else { throw CloudSyncError.unverifiedPublication }
        let (storedKDF, _) = try await readBack(FugueV2Constants.kdfFileName, maxBytes: 4096)
        guard (try? JSONDecoder().decode(FugueV2KDFDocument.self, from: storedKDF)) == expectedKDF else {
            throw CloudSyncError.unverifiedPublication
        }
        pushStats.uploadedManifest = true
        if putMeta.exactStrongETag != predecessor?.metadata.exactStrongETag {
            await reclaimRetiredRevisions(
                candidates, after: putMeta, manifest: committedManifest, publishedBodyTags: publishedBodyTags,
                transport: transport, validateConfiguration: validateConfiguration
            )
        }
        return (putMeta, committedManifest, pushStats, lineage.id)
    }


    private static func prepareRevisionCleanup(
        _ retention: inout WebDAVRevisionRetention, serverDate: Date?, transport: WebDAVObjectTransport,
        validateConfiguration: @MainActor @Sendable () throws -> Void
    ) async -> [WebDAVRevisionRetention.Retired] {
        var matching: [WebDAVRevisionRetention.Retired] = []
        for candidate in retention.candidates(on: serverDate) {
            do {
                try await validateConfiguration()
                let file = try await transport.fetchMetadata(relativePath: candidate.revision.fileName, timeout: 5)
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
        manifest: FugueV2Manifest, publishedBodyTags: [WebDAVRevisionKind: String],
        transport: WebDAVObjectTransport, validateConfiguration: @MainActor @Sendable () throws -> Void
    ) async {
        guard let first = candidates.first, let etag = publication.exactStrongETag else { return }
        do {
            for kind in WebDAVRevisionKind.allCases {
                guard let digest = kind.digest(in: manifest) else { continue }
                guard let expectedTag = publishedBodyTags[kind] else { return }
                try await validateConfiguration()
                let live = try await transport.fetchMetadata(relativePath: kind.fileName(digest: digest), timeout: 5)
                guard live.exactStrongETag == expectedTag else { return }
            }
            try await validateConfiguration()
            // Do not read this from the PUT request clock or from the local device. A fresh
            // HEAD verifies both the just-published representation and the server's grace period.
            let current = try await transport.fetchMetadata(relativePath: FugueV2Constants.manifestEncryptedFileName, timeout: 5)
            guard current.exactStrongETag == etag, let now = current.serverDate else { return }
            try await validateConfiguration()
            guard try await transport.verifiesRetirementPrecondition(first.revision, manifestETag: etag) else { return }
            for candidate in candidates {
                guard let observed = candidate.observedInactiveAt,
                      now.timeIntervalSince(observed) >= WebDAVRevisionRetention.minimumRetirementAge,
                      candidate.revision.kind.digest(in: manifest) != candidate.revision.digest else { continue }
                try await validateConfiguration()
                try await transport.deleteRetiredRevision(candidate.revision, manifestETag: etag)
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
        validateConfiguration: @escaping @MainActor @Sendable () throws -> Void = {},
        validateSnapshot: @MainActor @Sendable (FugueV2SnapshotLineage?) throws -> Void = { _ in },
        session: URLSession? = nil
    ) async throws -> FugueV2SyncPullResult {
        let transport = WebDAVObjectTransport(
            serverURL: serverURL,
            root: v2DirectoryPath(from: remotePath),
            username: username,
            password: password,
            session: session,
            validateRequest: validateConfiguration
        )
        func currentManifest() async throws -> RemoteManifest {
            guard let fetched = try await fetchManifest(transport: transport, passphrase: passphrase) else {
                throw WebDAVSyncError.remoteNotFound
            }
            return fetched
        }

        func read(_ fetched: RemoteManifest) async throws -> FugueV2SyncPullResult {
            try await validateSnapshot(fetched.snapshotLineage)
            return try await readSnapshot(fetched, transport: transport, cachedColdDigest: cachedColdDigest,
                                          cachedColdPlainData: cachedColdPlainData, coldCache: coldCache, casStore: casStore)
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
        _ fetched: RemoteManifest, transport: WebDAVObjectTransport,
        cachedColdDigest: String?, cachedColdPlainData: Data?, coldCache: WebDAVColdArchiveCache?,
        casStore: CASBlobStore
    ) async throws -> FugueV2SyncPullResult {
        let versioned = fetched.manifest.usesRevisionPaths == true
        func downloadRevision(_ kind: WebDAVRevisionKind, digest: String, legacyName: String) async throws -> Data {
            let name = versioned ? kind.fileName(digest: digest) : legacyName
            do {
                return try await transport.download(relativePath: name).0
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
            let maxBytes = max(0, FugueV2Constants.maximumArchiveBytes - hotRaw.count)
            let scope = try retentionScope(
                serverURL: transport.serverURL,
                manifestPath: transport.fullPath(for: FugueV2Constants.manifestEncryptedFileName),
                username: transport.username
            )
            let resolved = try await FugueV2SyncSupport.resolveColdArchive(
                digest: remoteColdDigest,
                key: fetched.key,
                maxBytes: maxBytes,
                cachedDigest: cachedColdDigest,
                cachedPlainData: cachedColdPlainData,
                coldCache: coldCache,
                cacheScope: scope,
                mismatchError: FugueV2CryptoError.invalidManifest
            ) {
                try await downloadRevision(
                    .cold,
                    digest: remoteColdDigest,
                    legacyName: FugueV2Constants.coldArchiveEncryptedFileName
                )
            }
            coldRaw = resolved.data
            reusedCold = resolved.reusedCache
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
            let (encBlob, metadata) = try await transport.download(
                relativePath: "\(FugueV2Constants.blobsDirectoryName)/\(name)",
                maxBytes: BackupService.maximumFileBytes
            )
            guard !metadata.wasRedirected else { throw CloudSyncError.unverifiedPublication }
            let raw = try FugueV2SyncSupport.openVerifiedBlob(encBlob, digest: lower, key: fetched.key)
            // Each staged object is released after installation. Leave room for the one
            // additional copy required by the CAS atomic write during that pass.
            largestStagedBlob = max(largestStagedBlob, raw.count)
            let capacityValues = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            let freeSpace: Int64? = capacityValues?.volumeAvailableCapacityForImportantUsage ?? capacityValues?.volumeAvailableCapacity.map(Int64.init)
            if let free = freeSpace, free < Int64(raw.count + largestStagedBlob) { throw CocoaError(.fileWriteOutOfSpace) }
            try pending.store.restoreData(raw, digest: lower)
            downloadedDigests.append(lower)
        }
        for digest in downloadedDigests {
            try Task.checkCancellation()
            guard let bytes = pending.store.loadData(forDigest: digest) else { throw BackupError.unrecognizedFormat }
            try casStore.restoreData(bytes, digest: digest)
            try FileManager.default.removeItem(at: pending.store.fileURL(forDigest: digest))
        }

        // Check the aggregate byte limit and readability now. Import resolves one volume at a time.
        try FugueV2Packager.loadBookChapters(in: &payload.archive, from: casStore, retainText: false)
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
