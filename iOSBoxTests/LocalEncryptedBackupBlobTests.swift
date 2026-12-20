import CryptoKit
import Foundation
import FugueCore
import FuguePersistence
import SwiftData
import XCTest
@testable import iOSBox

final class LocalEncryptedBackupBlobTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let key = SymmetricKey(size: .bits256)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testMappedBufferChecksLengthsAndOutlivesTheScratchFile() throws {
        let count = BackupByteBuffer.memoryLimit + 1
        let bytes = try BackupByteBuffer.collect(count: count) { append in
            let part = Data(repeating: 19, count: 256 * 1024)
            for _ in 0..<16 { try append(part) }
            try append(Data([82]))
        }
        XCTAssertEqual(bytes.count, count)
        XCTAssertEqual(bytes.first, 19)
        XCTAssertEqual(bytes.last, 82)
        XCTAssertThrowsError(try BackupByteBuffer.collect(count: count) { try $0(Data([1])) })
        XCTAssertThrowsError(try BackupByteBuffer.collect(count: 1) { try $0(Data([1, 2])) })
    }

    func testLargeV1RoundTripAndPaddedChunkRejection() throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: String(repeating: "中", count: 1_500_000),
                                    providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let data = try EncryptedBackupEnvelopeCrypto.encryptPayload(payload, password: "roundtrip-test")
        let (metadata, combined) = try EncryptedBackupEnvelopeCrypto.decodeEnvelope(data)
        XCTAssertTrue(metadata.combinedCiphertextBase64.isEmpty)
        XCTAssertGreaterThan(combined.count, BackupByteBuffer.memoryLimit)
        let result = try EncryptedBackupEnvelopeCrypto.decryptPayload(data: data, password: "roundtrip-test")
        XCTAssertEqual(result.archive.appVersion.utf8.count, archive.appVersion.utf8.count)
        var malformed = data
        malformed[malformed.startIndex + #"{"combinedCiphertextBase64":""#.utf8.count + 256 * 1024 - 1] = 61
        XCTAssertThrowsError(try EncryptedBackupEnvelopeCrypto.decodeEnvelope(malformed))
        let legacy = Data(#"{"iterations":600000,"magic":"IOSBOX_ENCRYPTED_BACKUP_V1","saltBase64":"AA==","combinedCiphertextBase64":"\/w=="}"#.utf8)
        XCTAssertEqual(try EncryptedBackupEnvelopeCrypto.decodeEnvelope(legacy).1, Data([255]))
    }

    func testScratchRequiresRoomForBothFilesAndSkipsSmallAttachments() {
        let threshold = 4 * 1024 * 1024 + 12 + 16
        XCTAssertFalse(FugueV2LocalBackupBlob.usesScratchFile(byteCount: threshold, availableBytes: Int.max))
        let large = threshold + 1
        XCTAssertFalse(FugueV2LocalBackupBlob.usesScratchFile(byteCount: large, availableBytes: nil))
        XCTAssertFalse(FugueV2LocalBackupBlob.usesScratchFile(byteCount: large, availableBytes: 2 * large - 1))
        XCTAssertTrue(FugueV2LocalBackupBlob.usesScratchFile(byteCount: large, availableBytes: 2 * large))
    }

    func testPreparedBlobPublishesVerifiedCopyAfterSourceChanges() throws {
        let staging = CASBlobStore(rootDirectory: root.appendingPathComponent("staged"))
        let destination = CASBlobStore(rootDirectory: root.appendingPathComponent("destination"))
        let bytes = Data("original payload".utf8)
        let digest = try staging.storeData(bytes)
        let prepared = try staging.prepareBlob(forDigest: digest)
        let file = try staging.fileURL(forDigest: digest)
        try Data("changed payload".utf8).write(to: file)
        XCTAssertThrowsError(try staging.prepareBlob(forDigest: digest))
        XCTAssertFalse(destination.contains(digest: digest))
        try destination.publish(prepared)
        XCTAssertEqual(destination.loadData(forDigest: digest), bytes)
    }

    func testOriginalPDFDigestCacheRevalidatesChangedSourceAndBlob() throws {
        let store = BookPDFSourceStore(rootDirectory: root.appendingPathComponent("pdf"))
        let cas = CASBlobStore(rootDirectory: root.appendingPathComponent("cas"))
        let source = Data("pdf source bytes".utf8)
        let id = UUID(contentOf: source)
        try store.save(pdfData: source, for: id)
        let digest = try store.backupDigest(for: id, in: cas)
        XCTAssertEqual(store.cachedDigest(for: id, in: cas), digest)

        let changed = Data(repeating: 0, count: source.count)
        try changed.write(to: cas.fileURL(forDigest: digest), options: .atomic)
        XCTAssertNil(store.cachedDigest(for: id, in: cas))
        XCTAssertEqual(try store.backupDigest(for: id, in: cas), digest)
        XCTAssertEqual(cas.loadData(forDigest: digest), source)

        try changed.write(to: store.fileURL(for: id), options: .atomic)
        XCTAssertNil(store.cachedDigest(for: id, in: cas))
        XCTAssertThrowsError(try store.backupDigest(for: id, in: cas))
    }

    func testLargeArchiveRemainsReadableAndFailedExportPreservesPreviousFile() throws {
        let store = CASBlobStore(rootDirectory: root.appendingPathComponent("source"))
        let raw = Data(repeating: 0x72, count: 4 * 1024 * 1024 + 1)
        let digest = try store.storeData(raw)
        let book = BookVolume.Snapshot(id: UUID(), title: "Attachment", importedAt: Date(), originalPDFDigest: digest)
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                    providers: [], presets: [], conversations: [], books: [book])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        let zip = root.appendingPathComponent("backup")
        let password = "large-backup-fixture"
        try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: password, to: zip, casStore: store)

        let reader = try ZIPFoundationContainerReader(openingAt: zip)
        let kdfEntry = try XCTUnwrap(reader.readEntry(path: FugueV2Constants.kdfFileName))
        let kdf = try JSONDecoder().decode(FugueV2KDFDocument.self, from: kdfEntry)
        XCTAssertEqual(kdf.formatVersion, FugueV2Constants.revisionedFormatVersion)
        let salt = try XCTUnwrap(Data(base64Encoded: kdf.saltBase64))
        let originalKey = try FugueV2Crypto.deriveKey(password: password, salt: salt, iterations: kdf.iterations)
        let name = FugueV2Crypto.blobFileName(digest, key: originalKey, keyed: true)
        let combined = try XCTUnwrap(reader.readEntry(path: "blobs/\(name)"))
        XCTAssertEqual(try FugueV2Crypto.openBlob(combined, digest: digest, using: originalKey), raw)

        let destination = CASBlobStore(rootDirectory: root.appendingPathComponent("destination"))
        let imported = try FugueV2Packager.readStreamingArchiveFile(at: zip, password: password, casStore: destination)
        XCTAssertEqual(imported.archive.books?.first?.originalPDFDigest, digest)
        XCTAssertEqual(destination.loadData(forDigest: digest), raw)

        let saved = try Data(contentsOf: zip)
        try Data(repeating: 0x73, count: raw.count).write(to: store.fileURL(forDigest: digest))
        XCTAssertThrowsError(try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: password,
                                                                           to: zip, casStore: store))
        XCTAssertEqual(try Data(contentsOf: zip), saved)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["source", "destination", "backup"])
    }

    func testPlainBackupCannotBeOpenedByPasswordProtectedReader() throws {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now, appVersion: "",
                                    providers: [], presets: [], conversations: [])
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "private")
        let zip = root.appendingPathComponent("plain.fuguebackup")
        try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: nil, to: zip)
        let plain = try FugueV2Packager.readStreamingArchiveFile(at: zip, password: nil)
        XCTAssertTrue(plain.tavilyAPIKey.isEmpty)
        XCTAssertThrowsError(try EncryptedBackupService.decryptFile(at: zip, password: "password"))
        var partition = try FugueV2Packager.partitionPayload(payload, isEncrypted: true)
        partition.manifest.isEncrypted = false
        let assembled = try FugueV2Packager.assembleFullPayload(hotData: partition.hotData, coldData: partition.coldData,
                                                               manifest: partition.manifest)
        XCTAssertTrue(assembled.tavilyAPIKey.isEmpty)
    }

    func testCancelledExportPreservesExistingBackup() async throws {
        let zip = root.appendingPathComponent("backup")
        let previous = Data("previous backup".utf8)
        try previous.write(to: zip)
        let worker = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                        providers: [], presets: [], conversations: [])
            let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
            try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: "cancelled-export", to: zip)
        }
        do {
            try await worker.value
            XCTFail("Cancelled export completed")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: zip), previous)
    }

    func testOriginalUnkeyedBlobRestoresAndInvalidBlobsPreserveExistingCASFile() throws {
        let raw = Data(repeating: 0x25, count: 4 * 1024 * 1024 + 1)
        let digest = CASBlobStore.sha256Hex(of: raw)
        let valid = try FugueV2Crypto.sealBlob(raw, digest: digest, using: key)
        var badTag = valid
        badTag[badTag.count - 1] ^= 1
        let badDigest = try FugueV2Crypto.sealBlob(Data(repeating: 0x31, count: raw.count), digest: digest, using: key)
        let store = CASBlobStore(rootDirectory: root.appendingPathComponent("destination"))
        let target = try store.fileURL(forDigest: digest)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previous = Data("existing contents".utf8)
        try previous.write(to: target)

        for (name, bytes) in [("invalid-tag", badTag), ("invalid-digest", badDigest), ("invalid-crc", valid), ("valid", valid)] {
            let zip = root.appendingPathComponent(name)
            let path = "blobs/\(digest).enc"
            try ZIPFoundationContainerWriter(creatingAt: zip).writeEntry(path: path, data: bytes, compressed: false)
            if name == "invalid-crc" {
                var archive = try Data(contentsOf: zip)
                let prefix = try XCTUnwrap(archive.range(of: bytes.prefix(32)))
                archive[prefix.lowerBound] ^= 1
                try archive.write(to: zip)
            }
            let reader = try ZIPFoundationContainerReader(openingAt: zip)
            if name == "valid" {
                try FugueV2LocalBackupBlob.restore(digest, keyedName: false, from: reader, to: store, using: key)
                XCTAssertEqual(try Data(contentsOf: target), raw)
            } else {
                XCTAssertThrowsError(try FugueV2LocalBackupBlob.restore(digest, keyedName: false,
                                                                        from: reader, to: store, using: key))
                XCTAssertEqual(try Data(contentsOf: target), previous)
            }
        }
    }

    func testV1EncryptedBackupDetectionWorksBeyond4KBAndCASMaintenanceSkipsCorruptDrafts() async throws {
        let v1JSON = root.appendingPathComponent("large-v1.json")
        let padding = String(repeating: "A", count: 8192)
        let envelope = #"{"combinedCiphertextBase64":"\#(padding)","iterations":600000,"magic":"IOSBOX_ENCRYPTED_BACKUP_V1","saltBase64":"AAAAAAAAAAAAAAAAAAAAAA=="}"#
        try Data(envelope.utf8).write(to: v1JSON)
        XCTAssertTrue(EncryptedBackupEnvelopeCrypto.isEncryptedBackupFile(at: v1JSON))

        let casDir = root.appendingPathComponent("cas")
        let draftDir = root.appendingPathComponent("drafts")
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        let store = CASBlobStore(rootDirectory: casDir)
        let orphanDigest = try store.storeData(Data("orphan-blob".utf8))
        let corruptDraft = draftDir.appendingPathComponent("\(UUID().uuidString).corrupt-123.json")
        try Data("{bad-json".utf8).write(to: corruptDraft)

        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let report = await CASMaintenanceCoordinator.sweepOrphans(
            in: container,
            draftDirectory: draftDir,
            casStore: store,
            gracePeriod: 0
        )
        XCTAssertEqual(report.scannedCount, 1)
        XCTAssertEqual(report.deletedCount, 1)
        XCTAssertFalse(store.contains(digest: orphanDigest))
    }
}
