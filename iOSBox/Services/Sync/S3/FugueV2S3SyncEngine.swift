import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// Stateless end-to-end encrypted `Fugue/v2` S3 / R2 push & pull protocol engine.
enum FugueV2S3SyncEngine {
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
        var prunedRevisions: Int = 0
    }

    struct PullResult: Sendable {
        let payload: EncryptedBackupService.FullPayload
        let manifestETag: String?
        let downloadedBlobs: Int
        let reusedCachedColdArchive: Bool
        let derivedKey: DerivedKeyContext
    }

    private static let parallelBlobSizeLimit = 2 * 1024 * 1024
    private static let maxBlobConcurrency = 4
    private static let maxListedBlobKeys = 50_000

    static func cacheScope(for config: S3SyncConfig) -> String {
        let identity = [
            config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            config.bucket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            config.normalizedPrefix
        ]
        if let encoded = try? JSONEncoder().encode(identity) {
            return FugueV2Crypto.sha256Hex(of: encoded)
        }
        return "default"
    }

    private static func validateKDF(_ kdf: FugueV2KDFDocument) throws -> Data {
        guard kdf.isEncrypted,
              kdf.algorithm == FugueV2Constants.kdfAlgorithm,
              (FugueV2Constants.formatVersion...FugueV2Constants.revisionedFormatVersion).contains(kdf.formatVersion),
              let salt = Data(base64Encoded: kdf.saltBase64),
              salt.count >= 16 else {
            throw EncryptedBackupError.invalidEnvelope
        }
        return salt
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
        cachedKey: DerivedKeyContext? = nil
    ) async throws -> PushReport {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Load or initialize kdf.json (reusing existing remote salt so all devices share key derivation).
        let kdf: FugueV2KDFDocument
        let remoteKDFMeta = try await transport.headObject(relativePath: FugueV2Constants.kdfFileName)
        if remoteKDFMeta.exists {
            let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
            kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
            _ = try validateKDF(kdf)
        } else {
            let salt = try FugueV2Crypto.randomSalt()
            let fresh = FugueV2KDFDocument(
                formatVersion: FugueV2Constants.revisionedFormatVersion,
                saltBase64: salt.base64EncodedString(),
                isEncrypted: true
            )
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
            } catch S3SyncError.preconditionFailed {
                let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
                kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
                _ = try validateKDF(kdf)
            }
        }

        let keyContext = try resolveKey(password: password, kdf: kdf, cachedKey: cachedKey)
        let key = keyContext.key

        // 2. Check existing remote manifest to deduplicate cold archive and blobs.
        var previousManifest: FugueV2Manifest?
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
            previousManifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        }

        // 3. Partition payload into hot, cold, and CAS blob digests.
        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore,
            previousRemoteRevision: previousManifest
        )

        // 4. Deduplicate existing blobs using paginated ListObjectsV2, then upload missing blobs with bounded concurrency.
        var knownRemoteBlobPaths = Set<String>()
        if let listed = try? await transport.listObjects(
            prefix: FugueV2Constants.blobsDirectoryName + "/",
            maxKeys: maxListedBlobKeys
        ) {
            knownRemoteBlobPaths.formUnion(listed)
        }

        var uploadedBlobs = 0
        var skippedBlobs = 0
        var smallCandidates: [(digest: String, relPath: String)] = []
        var largeCandidates: [(digest: String, relPath: String)] = []

        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            if knownRemoteBlobPaths.contains(relPath) {
                skippedBlobs += 1
                continue
            }
            let size = (try? casStore.fileURL(forDigest: digest).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            if size <= parallelBlobSizeLimit {
                smallCandidates.append((digest, relPath))
            } else {
                largeCandidates.append((digest, relPath))
            }
        }

        @Sendable func uploadSingleBlob(digest: String, relPath: String) async throws -> Bool {
            try Task.checkCancellation()
            let head = try await transport.headObject(relativePath: relPath)
            if head.exists {
                return false
            }
            guard let raw = casStore.loadData(forDigest: digest),
                  FugueV2Crypto.sha256Hex(of: raw) == digest else {
                throw BackupError.unrecognizedFormat
            }
            let sealed = try FugueV2Crypto.sealBlob(raw, digest: digest, using: key)
            do {
                _ = try await transport.putObject(
                    relativePath: relPath,
                    data: sealed,
                    contentType: "application/octet-stream",
                    ifMatch: nil,
                    ifNoneMatch: "*"
                )
            } catch S3SyncError.preconditionFailed {
                // Immutable content-addressed object already uploaded concurrently.
            }
            return true
        }

        // Bounded concurrency for small blobs keeps memory fixed while dramatically speeding up multi-blob pushes.
        if !smallCandidates.isEmpty {
            var nextIndex = 0
            try await withThrowingTaskGroup(of: Bool.self) { group in
                let initialBatch = min(maxBlobConcurrency, smallCandidates.count)
                for _ in 0..<initialBatch {
                    let item = smallCandidates[nextIndex]
                    nextIndex += 1
                    group.addTask { try await uploadSingleBlob(digest: item.digest, relPath: item.relPath) }
                }
                while let wasUploaded = try await group.next() {
                    if wasUploaded { uploadedBlobs += 1 } else { skippedBlobs += 1 }
                    if nextIndex < smallCandidates.count {
                        let item = smallCandidates[nextIndex]
                        nextIndex += 1
                        group.addTask { try await uploadSingleBlob(digest: item.digest, relPath: item.relPath) }
                    }
                }
            }
        }

        // Keep large blobs serial to maintain bounded peak heap usage.
        for item in largeCandidates {
            if try await uploadSingleBlob(digest: item.digest, relPath: item.relPath) {
                uploadedBlobs += 1
            } else {
                skippedBlobs += 1
            }
        }

        // 5. Upload revisioned cold & hot state objects.
        var uploadedCold = false
        if let coldData = partitioned.coldData, let coldDigest = partitioned.manifest.coldRevisionDigest {
            let coldPath = "cold-\(coldDigest).enc"
            let coldHead = try await transport.headObject(relativePath: coldPath)
            if !coldHead.exists {
                let sealedCold = try FugueV2Crypto.compressAndSeal(coldData, using: key, aadContext: "cold-archive")
                _ = try await transport.putObject(
                    relativePath: coldPath,
                    data: sealedCold,
                    contentType: "application/octet-stream",
                    ifMatch: nil,
                    ifNoneMatch: nil
                )
                uploadedCold = true
            }
        }

        var uploadedHot = false
        let hotPath = "hot-\(partitioned.manifest.hotRevisionDigest).enc"
        let hotHead = try await transport.headObject(relativePath: hotPath)
        if !hotHead.exists {
            let sealedHot = try FugueV2Crypto.compressAndSeal(partitioned.hotData, using: key, aadContext: "hot-state")
            _ = try await transport.putObject(
                relativePath: hotPath,
                data: sealedHot,
                contentType: "application/octet-stream",
                ifMatch: nil,
                ifNoneMatch: nil
            )
            uploadedHot = true
        }

        // 6. Publish manifest atomically with conditional ETag guard (If-Match / If-None-Match).
        var manifest = partitioned.manifest
        manifest.formatVersion = FugueV2Constants.revisionedFormatVersion
        manifest.usesKeyedBlobNames = true
        manifest.usesRevisionPaths = true
        let manifestData = try encoder.encode(manifest)
        let sealedManifest = try FugueV2Crypto.compressAndSeal(
            manifestData,
            using: key,
            aadContext: "revisioned-manifest"
        )
        let putMeta = try await transport.putObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            data: sealedManifest,
            contentType: "application/octet-stream",
            ifMatch: expectedManifestETag,
            ifNoneMatch: expectedManifestETag == nil ? "*" : nil
        )

        // 7. Best-effort GC of superseded revisioned hot/cold snapshots (retaining active + immediate predecessor).
        let prunedRevisions = await pruneSupersededRevisions(
            currentManifest: manifest,
            previousManifest: previousManifest,
            transport: transport
        )

        return PushReport(
            uploadedBlobs: uploadedBlobs,
            skippedBlobs: skippedBlobs,
            uploadedCold: uploadedCold,
            uploadedHot: uploadedHot,
            manifestETag: putMeta.etag,
            prunedRevisions: prunedRevisions
        )
    }

    private static func pruneSupersededRevisions(
        currentManifest: FugueV2Manifest,
        previousManifest: FugueV2Manifest?,
        transport: any SyncObjectTransport
    ) async -> Int {
        var keep = Set<String>()
        keep.insert("hot-\(currentManifest.hotRevisionDigest).enc")
        if let currentCold = currentManifest.coldRevisionDigest {
            keep.insert("cold-\(currentCold).enc")
        }
        if let prev = previousManifest {
            keep.insert("hot-\(prev.hotRevisionDigest).enc")
            if let prevCold = prev.coldRevisionDigest {
                keep.insert("cold-\(prevCold).enc")
            }
        }

        var pruned = 0
        for prefix in ["hot-", "cold-"] {
            guard !Task.isCancelled else { break }
            guard let existing = try? await transport.listObjects(prefix: prefix, maxKeys: 2000) else { continue }
            for path in existing {
                guard !Task.isCancelled else { break }
                guard path.hasPrefix(prefix),
                      path.hasSuffix(".enc"),
                      !path.contains("/"),
                      path != FugueV2Constants.hotStateEncryptedFileName,
                      path != FugueV2Constants.coldArchiveEncryptedFileName,
                      !keep.contains(path) else {
                    continue
                }
                if (try? await transport.deleteObject(relativePath: path, ifMatch: nil)) != nil {
                    pruned += 1
                }
            }
        }
        return pruned
    }

    static func pullPayload(
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        reusableStore: CASBlobStore? = nil,
        coldCache: ColdArchiveCache? = nil,
        coldCacheScope: String = "default",
        cachedKey: DerivedKeyContext? = nil
    ) async throws -> PullResult {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        let keyContext = try resolveKey(password: password, kdf: kdf, cachedKey: cachedKey)
        let key = keyContext.key

        let (encManifest, manifestMeta) = try await transport.getObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            maxBytes: 4 * 1024 * 1024
        )
        let manifestPlain = try FugueV2Crypto.openRemoteManifest(encManifest, using: key)
        let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        try FugueV2Packager.validateManifest(manifest, encrypted: true)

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
        if !missingDigests.isEmpty {
            let concurrency = min(maxBlobConcurrency, missingDigests.count)
            var nextIndex = 0
            try await withThrowingTaskGroup(of: Void.self) { group in
                @Sendable func fetchAndRestore(digest: String) async throws {
                    try Task.checkCancellation()
                    let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: keyedNames)
                    let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
                    let (encBlob, _) = try await transport.getObject(relativePath: relPath, maxBytes: BackupService.maximumFileBytes)
                    let plain = try FugueV2Crypto.openBlob(encBlob, digest: digest, using: key)
                    guard FugueV2Crypto.sha256Hex(of: plain) == digest.lowercased() else {
                        throw EncryptedBackupError.wrongPasswordOrCorrupted
                    }
                    try casStore.restoreData(plain, digest: digest)
                }

                for _ in 0..<concurrency {
                    let digest = missingDigests[nextIndex]
                    nextIndex += 1
                    group.addTask { try await fetchAndRestore(digest: digest) }
                }
                while try await group.next() != nil {
                    downloadedBlobs += 1
                    if nextIndex < missingDigests.count {
                        let digest = missingDigests[nextIndex]
                        nextIndex += 1
                        group.addTask { try await fetchAndRestore(digest: digest) }
                    }
                }
            }
        }

        let hotPath = manifest.usesRevisionPaths == true
            ? "hot-\(manifest.hotRevisionDigest).enc"
            : FugueV2Constants.hotStateEncryptedFileName
        let (encHot, _) = try await transport.getObject(relativePath: hotPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
        let hotData = try FugueV2Crypto.openAndDecompress(encHot, using: key, aadContext: "hot-state")

        let coldData: Data?
        var reusedCachedColdArchive = false
        if let coldDigest = manifest.coldRevisionDigest {
            if let cached = coldCache?.read(
                scope: coldCacheScope,
                digest: coldDigest,
                key: key,
                limit: FugueV2Constants.maximumArchiveBytes
            ) {
                coldData = cached
                reusedCachedColdArchive = true
            } else {
                let coldPath = manifest.usesRevisionPaths == true
                    ? "cold-\(coldDigest).enc"
                    : FugueV2Constants.coldArchiveEncryptedFileName
                let (encCold, _) = try await transport.getObject(relativePath: coldPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
                let decodedCold = try FugueV2Crypto.openAndDecompress(encCold, using: key, aadContext: "cold-archive")
                guard FugueV2Crypto.sha256Hex(of: decodedCold) == coldDigest.lowercased() else {
                    throw EncryptedBackupError.wrongPasswordOrCorrupted
                }
                coldCache?.store(encCold, scope: coldCacheScope, digest: coldDigest)
                coldData = decodedCold
            }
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
            derivedKey: keyContext
        )
    }
}
