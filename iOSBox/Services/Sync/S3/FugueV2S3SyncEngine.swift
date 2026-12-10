import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// Stateless end-to-end encrypted `Fugue/v2` S3 / R2 push & pull protocol engine.
enum FugueV2S3SyncEngine {
    static func coldRevisionNamespace(key: SymmetricKey, scope: String) -> String {
        let input = Data(("fugue.s3.cold-namespace.v1:" + scope).utf8)
        return HMAC<SHA256>.authenticationCode(for: input, using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    struct DerivedKeyContext: Sendable {
        let kdf: FugueV2KDFDocument
        let key: SymmetricKey
    }

    struct PushReport: Equatable, Sendable {
        var uploadedBlobs: Int
        var skippedBlobs: Int
        var uploadedCold: Bool
        var uploadedHot: Bool
        var manifestETag: String?
        var checkpoint: UUID
    }

    struct PullResult: Sendable {
        let payload: EncryptedBackupService.FullPayload
        let manifestETag: String?
        let downloadedBlobs: Int
        let reusedCachedColdArchive: Bool
        let derivedKey: DerivedKeyContext
        let snapshotLineage: FugueV2SnapshotLineage?
    }

    private static let parallelBlobSizeLimit = 2 * 1024 * 1024
    private static let maxBlobConcurrency = 4
    private static let maxListedBlobKeys = 50_000

    static func cacheScope(for config: S3SyncConfig) -> String {
        let raw = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: raw)
        let scheme = components?.scheme?.lowercased()
        let host = components?.host?.lowercased()
        components?.scheme = scheme
        components?.host = host
        let identity = [
            components?.string ?? raw,
            config.bucket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            config.normalizedPrefix
        ]
        if let encoded = try? JSONEncoder().encode(identity) {
            return FugueV2Crypto.sha256Hex(of: encoded)
        }
        return "default"
    }

    private static func validateKDF(_ kdf: FugueV2KDFDocument) throws -> Data {
        try FugueV2SyncSupport.validateKDF(
            kdf,
            allowedFormatVersions: FugueV2Constants.formatVersion...FugueV2Constants.revisionedFormatVersion,
            invalidFormatError: EncryptedBackupError.invalidEnvelope
        )
    }

    private static func resolveKey(
        password: String,
        kdf: FugueV2KDFDocument,
        cachedKey: DerivedKeyContext?
    ) throws -> DerivedKeyContext {
        let salt = try validateKDF(kdf)
        if let cachedKey, cachedKey.kdf == kdf {
            return cachedKey
        }
        let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)
        return DerivedKeyContext(kdf: kdf, key: key)
    }

    static func pushPayload(
        _ fullPayload: EncryptedBackupService.FullPayload,
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        expectedManifestETag: String? = nil,
        cachedKey: DerivedKeyContext? = nil,
        checkpoint: UUID? = nil,
        allowLegacy: Bool = false,
        namespaceScope: String = "default",
        initializationProof: SyncInitializationProof? = nil,
        pushVerification: CloudSyncPushVerification = .strict,
        requireExactCheckpoint: Bool = false
    ) async throws -> PushReport {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }

        let encoder = FugueV2SyncSupport.makeEncoder()
        let decoder = FugueV2SyncSupport.makeDecoder()

        // 1. Load or initialize kdf.json (reusing existing remote salt so all devices share key derivation).
        let kdf: FugueV2KDFDocument
        var createdKDFHere = false
        let remoteKDFMeta = try await transport.headObject(relativePath: FugueV2Constants.kdfFileName)
        if remoteKDFMeta.exists {
            let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
            kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
            _ = try validateKDF(kdf)
            guard kdf.iterations >= FugueV2Constants.pbkdf2Iterations else {
                throw FugueV2CryptoError.invalidKDF
            }
        } else {
            let salt = try FugueV2Crypto.randomSalt()
            let proposed = FugueV2KDFDocument(
                formatVersion: FugueV2Constants.revisionedFormatVersion,
                saltBase64: salt.base64EncodedString(),
                isEncrypted: true
            )
            let fresh = try initializationProof?.prepare(proposed) ?? proposed
            let kdfBytes = try encoder.encode(fresh)
            do {
                _ = try await transport.putObject(
                    relativePath: FugueV2Constants.kdfFileName,
                    data: kdfBytes,
                    contentType: "application/json",
                    ifMatch: nil,
                    ifNoneMatch: "*"
                )
                kdf = fresh
                createdKDFHere = true
            } catch S3SyncError.preconditionFailed {
                let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
                kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
                _ = try validateKDF(kdf)
            }
        }

        // Apply the publication policy to both existing KDFs and conflict reloads.
        guard kdf.iterations >= FugueV2Constants.pbkdf2Iterations else {
            throw FugueV2CryptoError.invalidKDF
        }
        let keyContext = try resolveKey(password: password, kdf: kdf, cachedKey: cachedKey)
        let key = keyContext.key

        // 2. Check existing remote manifest to deduplicate cold archive and blobs.
        var previousManifest: FugueV2Manifest?
        var previousLineage: FugueV2SnapshotLineage?
        let remoteManifestMeta = try await transport.headObject(relativePath: FugueV2Constants.manifestEncryptedFileName)
        if remoteManifestMeta.exists {
            let (encManifest, meta) = try await transport.getObject(
                relativePath: FugueV2Constants.manifestEncryptedFileName,
                maxBytes: 4 * 1024 * 1024
            )
            // A manifest created after an empty observation must be merged before publishing.
            guard let expectedManifestETag, !expectedManifestETag.isEmpty, meta.etag == expectedManifestETag else {
                throw S3SyncError.preconditionFailed
            }
            let manifestPlain = try FugueV2Crypto.openRemoteManifest(encManifest, using: key)
            let document = try decoder.decode(FugueV2ManifestDocument.self, from: manifestPlain)
            try FugueV2SnapshotLineage.validate(document.snapshotLineage, checkpoint: checkpoint, allowLegacy: allowLegacy)
            if requireExactCheckpoint, checkpoint == nil || document.snapshotLineage?.id != checkpoint {
                throw S3SyncError.preconditionFailed
            }
            try FugueV2Packager.validateManifest(document.manifest, encrypted: true)
            previousManifest = document.manifest
            previousLineage = document.snapshotLineage
        } else if checkpoint != nil {
            throw CloudSyncError.snapshotRollback
        } else if !createdKDFHere {
            // A pre-existing KDF requires evidence of local initialization.
            guard try initializationProof?.matches(kdf) ?? false else {
                throw S3SyncError.unverifiedInitialization
            }
        }

        let reusableManifest = pushVerification.permitsReuse(checkpoint: checkpoint, lineage: previousLineage) ? previousManifest : nil
        let reusableBlobSizes: [String: Int]
        if let reusableManifest, reusableManifest.usesKeyedBlobNames == true, let sizes = reusableManifest.blobPlainSizes {
            reusableBlobSizes = Dictionary(uniqueKeysWithValues: zip(reusableManifest.knownBlobDigests, sizes))
        } else {
            reusableBlobSizes = [:]
        }

        // 3. Partition payload into hot, cold, and CAS blob digests.
        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore,
            previousRemoteRevision: previousManifest,
            s3RevisionNamespace: coldRevisionNamespace(key: key, scope: namespaceScope)
        )

        // 4. Deduplicate existing blobs using paginated ListObjectsV2, then upload missing blobs with bounded concurrency.
        var knownRemoteBlobPaths = Set<String>()
        var listedSuccessfully = false
        if let listed = try? await transport.listObjects(
            prefix: FugueV2Constants.blobsDirectoryName + "/",
            maxKeys: maxListedBlobKeys
        ) {
            knownRemoteBlobPaths.formUnion(listed)
            listedSuccessfully = true
        }

        var uploadedBlobs = 0
        var skippedBlobs = 0
        struct BlobCandidate: Sendable {
            let digest: String
            let path: String
            let size: Int
            let listed: Bool
        }
        var smallCandidates: [BlobCandidate] = []
        var largeCandidates: [BlobCandidate] = []

        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
            let path = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            let localURL = try casStore.fileURL(forDigest: digest)
            guard let size = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size >= 0, size <= BackupService.maximumFileBytes - 28 else { throw BackupError.fileTooLarge }
            let candidate = BlobCandidate(digest: digest, path: path, size: size, listed: knownRemoteBlobPaths.contains(path))
            if size <= parallelBlobSizeLimit { smallCandidates.append(candidate) } else { largeCandidates.append(candidate) }
        }

        let skipHeadBeforePut = listedSuccessfully && knownRemoteBlobPaths.count < maxListedBlobKeys

        @Sendable func publishBlob(_ blob: BlobCandidate) async throws -> Bool {
            try Task.checkCancellation()
            var exists = blob.listed
            if blob.listed && reusableBlobSizes[blob.digest] == blob.size {
                let head = try await transport.headObject(relativePath: blob.path)
                exists = head.exists
                if exists, head.contentLength == Int64(blob.size + 28) { return false }
            } else if !exists && !skipHeadBeforePut {
                exists = try await transport.headObject(relativePath: blob.path).exists
            }
            var uploaded: Data?
            if !exists {
                let sealed = try FugueV2SyncSupport.loadAndSealBlob(digest: blob.digest, casStore: casStore, key: key)
                do {
                    _ = try await transport.putObject(relativePath: blob.path, data: sealed,
                                                      contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: "*")
                    uploaded = sealed
                } catch S3SyncError.preconditionFailed {
                    // A concurrent writer's ciphertext uses its own nonce and must be opened.
                }
            }
            let (stored, _) = try await transport.getObject(relativePath: blob.path, maxBytes: blob.size + 28)
            guard stored.count == blob.size + 28 else { throw EncryptedBackupError.wrongPasswordOrCorrupted }
            if let uploaded {
                guard stored == uploaded else { throw CloudSyncError.unverifiedPublication }
                return true
            }
            _ = try FugueV2SyncSupport.openVerifiedBlob(stored, digest: blob.digest, key: key)
            return false
        }

        // Bounded concurrency for small blobs keeps memory fixed while dramatically speeding up multi-blob pushes.
        if !smallCandidates.isEmpty {
            let results = try await FugueV2SyncSupport.runBoundedConcurrency(
                smallCandidates,
                maxConcurrency: maxBlobConcurrency
            ) { item in
                try await publishBlob(item)
            }
            for wasUploaded in results {
                if wasUploaded { uploadedBlobs += 1 } else { skippedBlobs += 1 }
            }
        }

        // Keep large blobs serial to maintain bounded peak heap usage.
        for item in largeCandidates {
            if try await publishBlob(item) {
                uploadedBlobs += 1
            } else {
                skippedBlobs += 1
            }
        }

        // 5. Upload revisioned cold & hot state objects.
        var uploadedCold = false
        if let coldData = partitioned.coldData, let coldDigest = partitioned.manifest.coldRevisionDigest {
            uploadedCold = try await uploadRevisionIfMissing(
                relativePath: "cold-\(coldDigest).enc",
                data: coldData,
                aadContext: "cold-archive",
                key: key,
                transport: transport,
                reuseExisting: reusableManifest?.usesRevisionPaths == true && reusableManifest?.coldRevisionDigest == coldDigest
            )
        }

        let uploadedHot = try await uploadRevisionIfMissing(
            relativePath: "hot-\(partitioned.manifest.hotRevisionDigest).enc",
            data: partitioned.hotData,
            aadContext: "hot-state",
            key: key,
            transport: transport
        )

        // 6. Publish manifest atomically with conditional ETag guard (If-Match / If-None-Match).
        var manifest = partitioned.manifest
        manifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        manifest.usesKeyedBlobNames = true
        manifest.usesRevisionPaths = true
        manifest.blobPlainSizes = try manifest.knownBlobDigests.map { digest in
            let url = try casStore.fileURL(forDigest: digest)
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size >= 0, size <= BackupService.maximumFileBytes - 28 else { throw BackupError.fileTooLarge }
            return size
        }
        let lineage = FugueV2SnapshotLineage.successor(of: previousLineage, localCheckpoint: checkpoint)
        let manifestData = try encoder.encode(FugueV2ManifestDocument(manifest: manifest, revisionRetention: nil, snapshotLineage: lineage))
        let sealedManifest = try FugueV2Crypto.compressAndSeal(
            manifestData,
            using: key,
            aadContext: "revisioned-manifest"
        )
        if previousManifest == nil && checkpoint == nil {
            try initializationProof?.recordPublication(sealedManifest, kdf: kdf, checkpoint: lineage.id)
        }
        let putMeta: SyncObjectMetadata
        do {
            putMeta = try await transport.putObject(
                relativePath: FugueV2Constants.manifestEncryptedFileName,
                data: sealedManifest,
                contentType: "application/octet-stream",
                ifMatch: expectedManifestETag,
                ifNoneMatch: expectedManifestETag == nil ? "*" : nil
            )
        } catch S3SyncError.preconditionFailed {
            if previousManifest == nil && checkpoint == nil {
                try? initializationProof?.discardRejectedPublication(sealedManifest, kdf: kdf, checkpoint: lineage.id)
            }
            throw S3SyncError.preconditionFailed
        }
        let (published, _) = try await transport.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024)
        guard published == sealedManifest else { throw CloudSyncError.unverifiedPublication }
        let (publishedKDF, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        guard (try? decoder.decode(FugueV2KDFDocument.self, from: publishedKDF)) == kdf else {
            throw CloudSyncError.unverifiedPublication
        }
        // Keep revision objects after publication. Readers may still be following an older
        // manifest, and another device may have staged a revision it has not yet published.
        // The manifest's conditional write does not make deleting those objects safe.
        return PushReport(
            uploadedBlobs: uploadedBlobs,
            skippedBlobs: skippedBlobs,
            uploadedCold: uploadedCold,
            uploadedHot: uploadedHot,
            manifestETag: putMeta.etag,
            checkpoint: lineage.id
        )
    }

    private static func uploadRevisionIfMissing(
        relativePath: String,
        data: Data,
        aadContext: String,
        key: SymmetricKey,
        transport: any SyncObjectTransport,
        reuseExisting: Bool = false
    ) async throws -> Bool {
        let head = try await transport.headObject(relativePath: relativePath)
        if reuseExisting, head.exists, let length = head.contentLength,
           length > 28, length <= Int64(FugueV2Constants.maximumArchiveBytes) { return false }
        var uploaded: Data?
        if !head.exists {
            let sealed = try FugueV2Crypto.compressAndSeal(data, using: key, aadContext: aadContext)
            do {
                _ = try await transport.putObject(relativePath: relativePath, data: sealed,
                                                  contentType: "application/octet-stream", ifMatch: nil, ifNoneMatch: "*")
                uploaded = sealed
            } catch S3SyncError.preconditionFailed {
                // Another writer installed this revision. Open its ciphertext before publishing a reference.
            }
        }
        // HEAD and PUT responses are not proof that the revision can be recovered.
        let (sealed, _) = try await transport.getObject(relativePath: relativePath, maxBytes: FugueV2Constants.maximumArchiveBytes)
        if let uploaded, uploaded == sealed { return true }
        let opened = try FugueV2Crypto.openAndDecompress(sealed, using: key, aadContext: aadContext, maxBytes: data.count)
        guard opened == data else {
            throw EncryptedBackupError.wrongPasswordOrCorrupted
        }
        return uploaded != nil
    }


    static func readSnapshotLineage(password: String, transport: any SyncObjectTransport) async throws -> FugueV2SnapshotLineage? {
        let decoder = FugueV2SyncSupport.makeDecoder()
        let (data, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: data)
        let key = try resolveKey(password: password, kdf: kdf, cachedKey: nil).key
        let (encrypted, _) = try await transport.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024)
        let plaintext = try FugueV2Crypto.openRemoteManifest(encrypted, using: key)
        return try decoder.decode(FugueV2ManifestDocument.self, from: plaintext).snapshotLineage
    }

    /// Recover only the exact initial manifest this installation proposed before
    /// an interrupted publication, and authenticate its contents before trust.
    static func recoverInitialCheckpoint(
        password: String, transport: any SyncObjectTransport, proof: SyncInitializationProof
    ) async throws -> UUID? {
        guard try proof.hasPendingPublication() else { return nil }
        let decoder = FugueV2SyncSupport.makeDecoder()
        let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard try proof.matches(kdf) else { return nil }
        let (encrypted, _) = try await transport.getObject(relativePath: FugueV2Constants.manifestEncryptedFileName, maxBytes: 4 * 1024 * 1024)
        guard let checkpoint = try proof.checkpoint(for: encrypted, kdf: kdf) else { return nil }
        let key = try resolveKey(password: password, kdf: kdf, cachedKey: nil).key
        let plaintext = try FugueV2Crypto.openRemoteManifest(encrypted, using: key)
        let document = try decoder.decode(FugueV2ManifestDocument.self, from: plaintext)
        try FugueV2Packager.validateManifest(document.manifest, encrypted: true)
        guard document.snapshotLineage?.id == checkpoint else { return nil }
        return checkpoint
    }

    static func pullPayload(
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        reusableStore: CASBlobStore? = nil,
        coldCache: ColdArchiveCache? = nil,
        coldCacheScope: String = "default",
        cachedKey: DerivedKeyContext? = nil,
        checkpoint: UUID? = nil,
        allowLegacy: Bool = false
    ) async throws -> PullResult {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }
        let decoder = FugueV2SyncSupport.makeDecoder()

        let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        let keyContext = try resolveKey(password: password, kdf: kdf, cachedKey: cachedKey)
        let key = keyContext.key

        let (encManifest, manifestMeta) = try await transport.getObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            maxBytes: 4 * 1024 * 1024
        )
        let manifestPlain = try FugueV2Crypto.openRemoteManifest(encManifest, using: key)
        let document = try decoder.decode(FugueV2ManifestDocument.self, from: manifestPlain)
        try FugueV2SnapshotLineage.validate(document.snapshotLineage, checkpoint: checkpoint, allowLegacy: allowLegacy)
        let manifest = document.manifest
        try FugueV2Packager.validateManifest(manifest, encrypted: true)
        let authenticatedSizes = manifest.blobPlainSizes.map {
            Dictionary(uniqueKeysWithValues: zip(manifest.knownBlobDigests, $0))
        }

        let keyedNames = manifest.usesKeyedBlobNames == true
        var missingDigests: [String] = []
        for digest in manifest.knownBlobDigests {
            try Task.checkCancellation()
            if (try? casStore.retainVerifiedBlob(digest: digest)) == true { continue }
            if let cached = reusableStore?.loadData(forDigest: digest, maximumBytes: BackupService.maximumFileBytes),
               CASBlobStore.sha256Hex(of: cached) == digest {
                try casStore.restoreData(cached, digest: digest)
                continue
            }
            missingDigests.append(digest)
        }

        var downloadedBlobs = 0
        // Remote sizes are untrusted. Do not hold several unauthenticated large
        // objects in memory at once while restoring a snapshot.
        for digest in missingDigests {
            try Task.checkCancellation()
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: keyedNames)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            let expectedSize = authenticatedSizes?[digest].map { $0 + 28 }
            let (encBlob, _) = try await transport.getObject(relativePath: relPath, maxBytes: expectedSize ?? BackupService.maximumFileBytes)
            if let expectedSize, encBlob.count != expectedSize { throw EncryptedBackupError.wrongPasswordOrCorrupted }
            let plain = try FugueV2SyncSupport.openVerifiedBlob(encBlob, digest: digest, key: key)
            try casStore.restoreData(plain, digest: digest)
            downloadedBlobs += 1
        }

        let hotPath = manifest.usesRevisionPaths == true
            ? "hot-\(manifest.hotRevisionDigest).enc"
            : FugueV2Constants.hotStateEncryptedFileName
        let (encHot, _) = try await transport.getObject(relativePath: hotPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
        let hotData = try FugueV2Crypto.openAndDecompress(encHot, using: key, aadContext: "hot-state")

        let coldData: Data?
        var reusedCachedColdArchive = false
        let remainingColdBytes = max(0, FugueV2Constants.maximumArchiveBytes - hotData.count)
        if let coldDigest = manifest.coldRevisionDigest {
            let resolved = try await FugueV2SyncSupport.resolveColdArchive(
                digest: coldDigest,
                key: key,
                maxBytes: remainingColdBytes,
                coldCache: coldCache,
                cacheScope: coldCacheScope,
                mismatchError: EncryptedBackupError.wrongPasswordOrCorrupted
            ) {
                let coldPath = manifest.usesRevisionPaths == true
                    ? "cold-\(coldDigest).enc"
                    : FugueV2Constants.coldArchiveEncryptedFileName
                let (encCold, _) = try await transport.getObject(relativePath: coldPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
                return encCold
            }
            coldData = resolved.data
            reusedCachedColdArchive = resolved.reusedCache
        } else {
            coldData = nil
        }

        let payload = try FugueV2Packager.assembleFullPayload(
            hotData: hotData,
            coldData: coldData,
            manifest: manifest,
            loadChapters: false,
            casStore: casStore
        )
        return PullResult(
            payload: payload,
            manifestETag: manifestMeta.etag,
            downloadedBlobs: downloadedBlobs,
            reusedCachedColdArchive: reusedCachedColdArchive,
            derivedKey: keyContext,
            snapshotLineage: document.snapshotLineage
        )
    }
}
