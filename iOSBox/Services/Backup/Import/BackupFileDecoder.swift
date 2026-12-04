import Foundation
import FugueCore

/// Security-scoped staging copy and multi-format backup decoder supporting `.fuguebackup` V2 ZIP
/// containers, V1–V8 JSON archives, and legacy conversation array exports.
enum BackupFileDecoder {
    static func stageImportFile(
        from url: URL,
        maximumBytes: Int = BackupArchiveValidator.maximumFileBytes
    ) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else {
            throw BackupError.unrecognizedFormat
        }
        guard size <= maximumBytes else { throw BackupError.fileTooLarge }
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-import-\(UUID().uuidString).backup")
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard FileManager.default.createFile(
            atPath: staged.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.complete]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let output = try FileHandle(forWritingTo: staged)
            defer { try? output.close() }
            var remaining = maximumBytes
            while let chunk = try input.read(upToCount: min(256 * 1024, remaining + 1)), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= remaining else { throw BackupError.fileTooLarge }
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            try Task.checkCancellation()
            return staged
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    static func decodeFile(at url: URL, staging: BackupBlobStaging? = nil) throws -> BackupDecodedArchive {
        if ZIPFoundationContainerReader.isZipFile(at: url) {
            let payload = try FugueV2Packager.readStreamingArchiveFile(
                at: url,
                password: nil,
                casStore: staging?.store ?? .shared
            )
            return .full(payload.archive)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let fileSize = values.fileSize else {
            throw BackupError.unrecognizedFormat
        }
        try BackupArchiveValidator.validateFileSize(fileSize)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: BackupArchiveValidator.maximumFileBytes + 1) ?? Data()
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> BackupDecodedArchive {
        try BackupArchiveValidator.validateFileSize(data.count)
        let decoder = BackupArchiveValidator.makeDecoder()
        // Count model records before JSONDecoder constructs the backup object graph.
        do {
            _ = try decoder.decode(BackupJSONImportShape.self, from: data)
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.unrecognizedFormat
        }
        if var archive = try? decoder.decode(BackupArchive.self, from: data) {
            guard archive.formatVersion <= BackupArchive.currentFormatVersion else {
                throw BackupError.newerFormat(archive.formatVersion)
            }
            for index in archive.conversations.indices {
                archive.conversations[index].assistanceSettings = archive.conversations[index].assistanceSettings?.forPersonaBackup
            }
            var content = BackupInlineContentResolver(exportStore: nil, remaining: BackupArchiveValidator.maximumFileBytes)
            try content.prepare(&archive)
            return .full(archive)
        }
        if let legacy = try? decoder.decode([LegacyExportConversation].self, from: data) {
            return .legacy(legacy)
        }
        if let header = try? decoder.decode(BackupFormatProbe.self, from: data),
           header.formatVersion > BackupArchive.currentFormatVersion {
            throw BackupError.newerFormat(header.formatVersion)
        }
        throw BackupError.unrecognizedFormat
    }
}
