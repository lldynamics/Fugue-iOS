import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// Stateless end-to-end encrypted `Fugue/v2` S3 / R2 push & pull protocol engine.
enum FugueV2S3SyncEngine {
    struct PushReport: Equatable, Sendable {
        var uploadedBlobs: Int
        var skippedBlobs: Int
        var uploadedCold: Bool
        var uploadedHot: Bool
        var manifestETag: String?
    }

    static func pushPayload(
        _ fullPayload: EncryptedBackupService.FullPayload,
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        expectedManifestETag: String? = nil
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
            guard kdf.isEncrypted, let salt = Data(base64Encoded: kdf.saltBase64), salt.count >= 16 else {
                throw EncryptedBackupError.invalidEnvelope
            }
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
            }
        }

        guard let salt = Data(base64Encoded: kdf.saltBase64) else {
            throw EncryptedBackupError.invalidEnvelope
        }
        let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)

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
            let manifestPlain: Data
            if let v3 = try? FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "revisioned-manifest") {
                manifestPlain = v3
            } else {
                manifestPlain = try FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "manifest")
            }
            previousManifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        }

        // 3. Partition payload into hot, cold, and CAS blob digests.
        let partitioned = try FugueV2Packager.partitionPayload(
            fullPayload,
            isEncrypted: true,
            casStore: casStore,
            previousRemoteRevision: previousManifest
        )

        // 4. Deduplicate existing blobs using remote manifest + S3 ListObjectsV2.
        var knownRemoteBlobPaths = Set<String>()
        if let listed = try? await transport.listObjects(prefix: FugueV2Constants.blobsDirectoryName + "/", maxKeys: 1000) {
            knownRemoteBlobPaths.formUnion(listed)
        }

        var uploadedBlobs = 0
        var skippedBlobs = 0
        for digest in partitioned.blobDigests {
            try Task.checkCancellation()
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: true)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            if knownRemoteBlobPaths.contains(relPath) {
                skippedBlobs += 1
                continue
            }
            let head = try await transport.headObject(relativePath: relPath)
            if head.exists {
                skippedBlobs += 1
                continue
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
            uploadedBlobs += 1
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

        return PushReport(
            uploadedBlobs: uploadedBlobs,
            skippedBlobs: skippedBlobs,
            uploadedCold: uploadedCold,
            uploadedHot: uploadedHot,
            manifestETag: putMeta.etag
        )
    }

    static func pullPayload(
        password: String,
        transport: any SyncObjectTransport,
        casStore: CASBlobStore = .shared,
        reusableStore: CASBlobStore? = nil
    ) async throws -> (payload: EncryptedBackupService.FullPayload, manifestETag: String?, downloadedBlobs: Int) {
        guard FugueV2Crypto.isValidExportPassword(password) else {
            throw EncryptedBackupError.emptyPassword
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let (kdfData, _) = try await transport.getObject(relativePath: FugueV2Constants.kdfFileName, maxBytes: 16 * 1024)
        let kdf = try decoder.decode(FugueV2KDFDocument.self, from: kdfData)
        guard kdf.isEncrypted, let salt = Data(base64Encoded: kdf.saltBase64) else {
            throw EncryptedBackupError.invalidEnvelope
        }
        let key = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)

        let (encManifest, manifestMeta) = try await transport.getObject(
            relativePath: FugueV2Constants.manifestEncryptedFileName,
            maxBytes: 4 * 1024 * 1024
        )
        let manifestPlain: Data
        if let v3 = try? FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "revisioned-manifest") {
            manifestPlain = v3
        } else {
            manifestPlain = try FugueV2Crypto.openAndDecompress(encManifest, using: key, aadContext: "manifest")
        }
        let manifest = try decoder.decode(FugueV2Manifest.self, from: manifestPlain)
        try FugueV2Packager.validateManifest(manifest, encrypted: true)

        let keyedNames = manifest.usesKeyedBlobNames == true
        var downloadedBlobs = 0
        for digest in manifest.knownBlobDigests {
            try Task.checkCancellation()
            if (try? casStore.retainVerifiedBlob(digest: digest)) == true { continue }
            if let cached = reusableStore?.loadData(forDigest: digest, maximumBytes: BackupService.maximumFileBytes),
               CASBlobStore.sha256Hex(of: cached) == digest {
                try casStore.restoreData(cached, digest: digest)
                continue
            }
            let blobName = FugueV2Crypto.blobFileName(digest, key: key, keyed: keyedNames)
            let relPath = "\(FugueV2Constants.blobsDirectoryName)/\(blobName)"
            let (encBlob, _) = try await transport.getObject(relativePath: relPath, maxBytes: BackupService.maximumFileBytes)
            let plain = try FugueV2Crypto.openBlob(encBlob, digest: digest, using: key)
            try casStore.restoreData(plain, digest: digest)
            downloadedBlobs += 1
        }

        let hotPath = manifest.usesRevisionPaths == true
            ? "hot-\(manifest.hotRevisionDigest).enc"
            : FugueV2Constants.hotStateEncryptedFileName
        let (encHot, _) = try await transport.getObject(relativePath: hotPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
        let hotData = try FugueV2Crypto.openAndDecompress(encHot, using: key, aadContext: "hot-state")

        let coldData: Data?
        if let coldDigest = manifest.coldRevisionDigest {
            let coldPath = manifest.usesRevisionPaths == true
                ? "cold-\(coldDigest).enc"
                : FugueV2Constants.coldArchiveEncryptedFileName
            let (encCold, _) = try await transport.getObject(relativePath: coldPath, maxBytes: FugueV2Constants.maximumArchiveBytes)
            coldData = try FugueV2Crypto.openAndDecompress(encCold, using: key, aadContext: "cold-archive")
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
        return (payload, manifestMeta.etag, downloadedBlobs)
    }
}
