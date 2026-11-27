import Foundation
import SQLite3
import SwiftData
import UIKit
import os

/// Builds the app's `ModelContainer`. Transient environment errors (locked device before first unlock,
/// file lock contention, or out-of-space) fall back to an in-memory recovery container without touching
/// the user's on-disk database. Only confirmed store corruption or incompatible schema errors archive
/// the damaged files and initialize a clean store.
enum PersistenceController {
    struct Result {
        let container: ModelContainer
        /// Non-nil when the store had to be rebuilt or entered temporary recovery; shown to the user.
        let startupNotice: String?
    }

    private static let logger = Logger(subsystem: "com.iosbox.app", category: "Persistence")
    private static let recoveryStoreName = "TransientRecovery"
    static let pendingRebuildNoticeKey = "com.iosbox.pendingDatabaseRebuildNotice.v1"

    static func makeRecoveryContainer(schema: Schema) throws -> ModelContainer {
        // SwiftData needs a writable backing store to initialize its in-memory SQLite schema.
        let configuration = ModelConfiguration(
            recoveryStoreName,
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    static func canCommitUserData(in context: ModelContext) -> Bool {
        let configurations = context.container.configurations
        return !configurations.isEmpty && configurations.allSatisfy {
            $0.allowsSave && !($0.isStoredInMemoryOnly && $0.name == recoveryStoreName)
        }
    }

    static func pendingRebuildNotice(in defaults: UserDefaults = .standard) -> String? {
        guard let text = defaults.string(forKey: pendingRebuildNoticeKey), !text.isEmpty else {
            return nil
        }
        return text
    }

    static func acknowledgePendingRebuildNotice(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pendingRebuildNoticeKey)
    }

    /// Returns `true` only when `error` indicates actual SQLite corruption or an unrecoverable
    /// schema/migration incompatibility, rather than device lock protection, disk full, or lock contention.
    static func shouldRebuildCorruptedStore(
        after error: Error,
        storeURL: URL? = nil,
        isProtectedDataAvailable: Bool
    ) -> Bool {
        guard isProtectedDataAvailable else { return false }

        var queue: [NSError] = [error as NSError] + extractMirroredErrors(from: error)
        var visited = Set<ObjectIdentifier>()
        var seenSignatures = Set<String>()
        var sawExplicitCorruptionOrMigration = false
        var needsOnDiskIntegrityVerification = false

        while let current = queue.first {
            queue.removeFirst()
            let objectID = ObjectIdentifier(current)
            let signature = "\(current.domain)|\(current.code)|\(current.localizedDescription)"
            guard visited.insert(objectID).inserted,
                  seenSignatures.insert(signature).inserted else { continue }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiples = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiples)
            }
            if let detailed = current.userInfo["NSDetailedErrors"] as? [NSError] {
                queue.append(contentsOf: detailed)
            }

            if isTransientOrEnvironmentalError(current) {
                return false
            }
            if isExplicitCorruptionOrMigrationError(current) {
                sawExplicitCorruptionOrMigration = true
            } else if current.domain.contains("SwiftData")
                || (current.domain == NSCocoaErrorDomain && [134060, 134070, 134080, 134180].contains(current.code)) {
                needsOnDiskIntegrityVerification = true
            }
        }

        if sawExplicitCorruptionOrMigration {
            return true
        }
        if needsOnDiskIntegrityVerification, let storeURL {
            return isSQLiteStoreCorrupted(at: storeURL)
        }
        return false
    }

    private static func extractMirroredErrors(from value: Any, depth: Int = 0) -> [NSError] {
        guard depth < 4 else { return [] }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first?.value else { return [] }
            if let err = wrapped as? Error {
                return [err as NSError] + extractMirroredErrors(from: err, depth: depth + 1)
            }
            return extractMirroredErrors(from: wrapped, depth: depth + 1)
        }
        var results: [NSError] = []
        for child in mirror.children {
            if let err = child.value as? Error {
                results.append(err as NSError)
                results.append(contentsOf: extractMirroredErrors(from: err, depth: depth + 1))
            } else {
                let childMirror = Mirror(reflecting: child.value)
                if childMirror.displayStyle == .optional || childMirror.displayStyle == .enum || childMirror.displayStyle == .struct {
                    results.append(contentsOf: extractMirroredErrors(from: child.value, depth: depth + 1))
                }
            }
        }
        return results
    }

    private static let transientSQLiteBaseCodes: Set<Int> = [
        Int(SQLITE_PERM),      // 3
        Int(SQLITE_ABORT),     // 4
        Int(SQLITE_BUSY),      // 5
        Int(SQLITE_LOCKED),    // 6
        Int(SQLITE_NOMEM),     // 7
        Int(SQLITE_READONLY),  // 8
        Int(SQLITE_INTERRUPT), // 9
        Int(SQLITE_IOERR),     // 10
        Int(SQLITE_FULL),      // 13
        Int(SQLITE_CANTOPEN),  // 14
        Int(SQLITE_PROTOCOL),  // 15
        Int(SQLITE_AUTH)       // 23
    ]

    private static func isTransientOrEnvironmentalError(_ nsError: NSError) -> Bool {
        if let embeddedSQLite = (nsError.userInfo["NSSQLiteErrorDomain"] as? NSNumber)?.intValue {
            let baseCode = embeddedSQLite & 0xFF
            if transientSQLiteBaseCodes.contains(baseCode) {
                return true
            }
        }

        switch nsError.domain {
        case NSCocoaErrorDomain:
            let transientCodes: Set<Int> = [
                NSFileLockingError,                  // 255
                NSFileReadNoPermissionError,         // 257
                NSFileWriteNoPermissionError,        // 513
                NSFileWriteOutOfSpaceError,          // 640
                NSFileWriteVolumeReadOnlyError,      // 642
                134090,                              // NSPersistentStoreTimeoutError
                134120                               // NSMigrationCancelledError
            ]
            if transientCodes.contains(nsError.code) { return true }
        case NSPOSIXErrorDomain:
            let transientPOSIX: Set<Int> = [
                Int(EPERM),   // 1
                Int(EIO),     // 5
                Int(ENOMEM),  // 12
                Int(EACCES),  // 13
                Int(EBUSY),   // 16
                Int(ENOSPC),  // 28
                Int(EROFS),   // 30
                Int(EAGAIN)   // 35
            ]
            if transientPOSIX.contains(nsError.code) { return true }
        case "NSSQLiteErrorDomain":
            let baseCode = nsError.code & 0xFF
            if transientSQLiteBaseCodes.contains(baseCode) { return true }
        default:
            break
        }

        let combinedMessage = errorDiagnosticText(nsError)
        let transientPhrases = [
            "database is locked",
            "database table is locked",
            "database or disk is full",
            "no space left on device",
            "out of space",
            "attempt to write a readonly database"
        ]
        if transientPhrases.contains(where: { combinedMessage.contains($0) }) {
            return true
        }
        return false
    }

    private static func isExplicitCorruptionOrMigrationError(_ nsError: NSError) -> Bool {
        if let embeddedSQLite = (nsError.userInfo["NSSQLiteErrorDomain"] as? NSNumber)?.intValue {
            let baseCode = embeddedSQLite & 0xFF
            if baseCode == Int(SQLITE_CORRUPT) || baseCode == Int(SQLITE_NOTADB) {
                return true
            }
        }
        if nsError.domain == "NSSQLiteErrorDomain" {
            let baseCode = nsError.code & 0xFF
            // 11 = SQLITE_CORRUPT, 26 = SQLITE_NOTADB
            if baseCode == 11 || baseCode == 26 { return true }
        }
        if nsError.domain == NSCocoaErrorDomain {
            // Explicit CoreData / SwiftData corrupt store or schema/migration incompatibility codes
            // (generic 134060/134070/134080/134180 must pass through on-disk SQLite integrity verification).
            let explicitCocoaCodes: Set<Int> = [
                NSFileReadCorruptFileError, // 259
                134020,                     // NSPersistentStoreInvalidTypeError / metadata mismatch
                134100,                     // NSPersistentStoreIncompatibleVersionHashError
                134110,                     // NSMigrationError
                134130,                     // NSMigrationMissingSourceModelError
                134140,                     // NSMigrationMissingMappingModelError
                134150,                     // NSMigrationManagerSourceStoreError
                134160,                     // NSMigrationManagerDestinationStoreError
                134170,                     // NSEntityMigrationPolicyError
                134190                      // inferred mapping model creation error
            ]
            if explicitCocoaCodes.contains(nsError.code) {
                return true
            }
        }
        let combinedMessage = errorDiagnosticText(nsError)
        let corruptionPhrases = [
            "database disk image is malformed",
            "file is not a database",
            "malformed database schema",
            "sqlite_corrupt",
            "sqlite_notadb"
        ]
        if corruptionPhrases.contains(where: { combinedMessage.contains($0) }) {
            return true
        }
        return false
    }

    private static func errorDiagnosticText(_ nsError: NSError) -> String {
        var parts: [String] = [nsError.localizedDescription]
        if let reason = nsError.localizedFailureReason { parts.append(reason) }
        if let debug = nsError.userInfo[NSDebugDescriptionErrorKey] as? String { parts.append(debug) }
        return parts.joined(separator: " ").lowercased()
    }

    /// Verifies on-disk SQLite integrity in read-only mode so generic `SwiftData` container errors
    /// caused by transient lock contention or low disk space never quarantine a healthy user store.
    static func isSQLiteStoreCorrupted(at storeURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeURL.path) else { return false }

        let sqliteMagic = Data("SQLite format 3\0".utf8)
        do {
            let handle = try FileHandle(forReadingFrom: storeURL)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: sqliteMagic.count) else {
                // Empty 0-byte placeholder file is not confirmed corruption.
                return false
            }
            if header.isEmpty { return false }
            if header.count < sqliteMagic.count || header != sqliteMagic {
                return true
            }
        } catch {
            // Permission or file lock error while probing header: treat as non-corrupt.
            return false
        }

        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openRC = sqlite3_open_v2(storeURL.path, &db, openFlags, nil)
        defer {
            if let db { sqlite3_close_v2(db) }
        }
        let baseOpenRC = openRC & 0xFF
        if baseOpenRC == SQLITE_CORRUPT || baseOpenRC == SQLITE_NOTADB {
            return true
        }
        guard openRC == SQLITE_OK, let db else {
            return false
        }

        sqlite3_busy_timeout(db, 100)

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &stmt, nil)
        let basePrepRC = prepRC & 0xFF
        if basePrepRC == SQLITE_CORRUPT || basePrepRC == SQLITE_NOTADB {
            if let stmt { sqlite3_finalize(stmt) }
            return true
        }
        guard prepRC == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return false
        }
        defer { sqlite3_finalize(stmt) }

        let stepRC = sqlite3_step(stmt)
        let baseStepRC = stepRC & 0xFF
        if baseStepRC == SQLITE_CORRUPT || baseStepRC == SQLITE_NOTADB {
            return true
        }
        if stepRC == SQLITE_ROW {
            let verdict = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            return verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "ok"
        }
        return false
    }

    @MainActor
    static func makeContainer(defaults: UserDefaults = .standard) -> Result {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        let protectedAvailable = UIApplication.shared.isProtectedDataAvailable

        if !protectedAvailable {
            logger.warning("Protected data unavailable during container init; entering non-destructive recovery container.")
            return fallbackRecoveryResult(
                schema: schema,
                notice: String(localized: "请解锁设备。受保护的数据可用后，将自动重新打开本地数据库。")
            )
        }

        do {
            try restoreInterruptedArchive(at: configuration.url)
        } catch {
            return fallbackRecoveryResult(schema: schema, notice: error.localizedDescription)
        }

        let initialError: Error
        do {
            let container = try open(schema: schema, configuration: configuration)
            return Result(container: container, startupNotice: pendingRebuildNotice(in: defaults))
        } catch {
            initialError = error
            logger.error("Failed to open store: \(String(describing: error), privacy: .public)")
        }

        guard shouldRebuildCorruptedStore(
            after: initialError,
            storeURL: configuration.url,
            isProtectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
        ) else {
            logger.warning("Transient/environmental store open failure; preserving on-disk store without rebuild.")
            return fallbackRecoveryResult(
                schema: schema,
                notice: String(localized: "数据库可能正被占用、权限受限或存储空间不足。请检查设备存储空间后重试。")
            )
        }

        // Confirmed corruption / incompatible migration: atomically archive all store files first.
        // If backup fails, never overwrite the unarchived user database.
        let backupFolder: URL
        do {
            backupFolder = try backupStoreFiles(at: configuration.url)
        } catch let partial as IncompleteArchive {
            return fallbackRecoveryResult(schema: schema, notice: partial.localizedDescription)
        } catch {
            return fallbackRecoveryResult(
                schema: schema,
                notice: String(localized: "本地数据库异常且自动归档备份未成功（可能存储空间不足），为保护原有文件未覆盖数据库。请清理设备空间后重试。")
            )
        }

        let location = String(localized: "已将旧数据库完整备份到 App 的 Application Support/\(backupFolder.lastPathComponent) 目录。")
        let notice = String(localized: "本地数据库结构损坏无法读取，已为你创建新的数据库。\(location)")
        DataSeeder.resetSeedFlagsForRebuiltStore(in: defaults)
        WebDAVAutoSyncCoordinator.resetSyncMetadataForRebuiltStore(in: defaults)
        defaults.set(notice, forKey: pendingRebuildNoticeKey)

        do {
            let container = try open(schema: schema, configuration: configuration)
            return Result(container: container, startupNotice: notice)
        } catch {
            logger.fault("Failed to recreate store: \(String(describing: error), privacy: .public)")
        }

        return fallbackRecoveryResult(
            schema: schema,
            notice: notice
        )
    }

    private static func fallbackRecoveryResult(schema: Schema, notice: String) -> Result {
        do {
            let container = try makeRecoveryContainer(schema: schema)
            return Result(container: container, startupNotice: notice)
        } catch {
            fatalError("无法初始化任何 ModelContainer: \(error)")
        }
    }

    static func open(schema: Schema, configuration: ModelConfiguration) throws -> ModelContainer {
        let container = try ModelContainer(
            for: schema,
            migrationPlan: IOSBoxMigrationPlan.self,
            configurations: [configuration]
        )
        // Runs exactly once per process, before any UI or generation exists.
        InterruptedStreamRecovery.run(in: container)
        return container
    }

    struct IncompleteArchive: LocalizedError {
        let folder: URL
        var errorDescription: String? {
            String(localized: "数据库归档尚未复原。可恢复的文件保存在 Application Support/\(folder.lastPathComponent)，请检查可用空间和文件权限后重试。")
        }
    }

    private static func archiveMarker(for store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent(".\(store.lastPathComponent).archive-in-progress")
    }

    /// A marker is written before moving anything so a restart cannot create a blank database
    /// alongside a WAL or external storage left behind by an interrupted rollback.
    static func restoreInterruptedArchive(at store: URL, move: (URL, URL) throws -> Void = FileManager.default.moveItem(at:to:)) throws {
        let fm = FileManager.default
        let marker = archiveMarker(for: store)
        let name: String
        do {
            name = try String(contentsOf: marker, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        guard name.hasPrefix("StoreBackup-"), !name.contains("/") else { throw CocoaError(.fileReadCorruptFile) }
        let folder = store.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        do {
            let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for file in files {
                try move(file, store.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent))
            }
            try fm.removeItem(at: marker)
            try? fm.removeItem(at: folder) // All archived files have been restored.
        } catch {
            throw IncompleteArchive(folder: folder)
        }
    }

    static func backupStoreFiles(at storeURL: URL, move: (URL, URL) throws -> Void = FileManager.default.moveItem(at:to:)) throws -> URL {
        let fm = FileManager.default
        try restoreInterruptedArchive(at: storeURL, move: move)
        let directory = storeURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = directory.appendingPathComponent("StoreBackup-\(stamp)-\(UUID().uuidString)", isDirectory: true)
        let name = storeURL.lastPathComponent
        let candidates = [name, name + "-wal", name + "-shm", ".\(storeURL.deletingPathExtension().lastPathComponent)_SUPPORT"]
        let present = Set(try fm.contentsOfDirectory(atPath: directory.path))
        guard present.contains(name) else { throw CocoaError(.fileReadNoSuchFile) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let marker = archiveMarker(for: storeURL)
        do {
            try Data(folder.lastPathComponent.utf8).write(to: marker, options: .withoutOverwriting)
        } catch {
            try? fm.removeItem(at: folder) // No files have been moved yet.
            throw error
        }
        do {
            for candidate in candidates where present.contains(candidate) {
                try move(directory.appendingPathComponent(candidate), folder.appendingPathComponent(candidate))
            }
            try fm.removeItem(at: marker)
            return folder
        } catch {
            try restoreInterruptedArchive(at: storeURL, move: move)
            throw error
        }
    }
}
