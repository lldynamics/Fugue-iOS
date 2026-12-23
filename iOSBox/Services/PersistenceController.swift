import CoreData
import Foundation
import SQLite3
import SwiftData
import UIKit
import os
import FugueCore
import FuguePersistence

/// Builds the app's `ModelContainer`. Transient environment errors (locked device before first unlock,
/// file lock contention, or out-of-space) fall back to an in-memory recovery container without touching
/// the user's on-disk database. Confirmed corruption triggers archiving and initialization of a clean store.
enum PersistenceController {
    struct Result {
        let container: ModelContainer
        /// Non-nil when the store had to be rebuilt or entered temporary recovery; shown to the user.
        let startupNotice: String?
    }

    private static let logger = FugueLog.persistence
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

    /// Migration and metadata errors alone are insufficient evidence to replace a store.
    static func shouldRebuildCorruptedStore(
        after error: Error,
        storeURL: URL? = nil,
        isProtectedDataAvailable: Bool
    ) -> Bool {
        guard isProtectedDataAvailable, !(error is LegacyStoreMigration.Failure) else { return false }

        var queue: [NSError] = [error as NSError] + extractMirroredErrors(from: error)
        var visited = Set<ObjectIdentifier>()
        var seenSignatures = Set<String>()
        var sawExplicitCorruption = false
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
            if isExplicitCorruptionError(current) {
                sawExplicitCorruption = true
            } else if current.domain.contains("SwiftData")
                || (current.domain == NSCocoaErrorDomain && (current.code == NSFileReadCorruptFileError
                    || (NSPersistentStoreInvalidTypeError...NSInferredMappingModelError).contains(current.code))) {
                needsOnDiskIntegrityVerification = true
            }
        }

        return sawExplicitCorruption || (needsOnDiskIntegrityVerification && storeURL.map(isSQLiteStoreCorrupted) == true)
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
        Int(SQLITE_PERM), Int(SQLITE_ABORT), Int(SQLITE_BUSY), Int(SQLITE_LOCKED),
        Int(SQLITE_NOMEM), Int(SQLITE_READONLY), Int(SQLITE_INTERRUPT), Int(SQLITE_IOERR),
        Int(SQLITE_FULL), Int(SQLITE_CANTOPEN), Int(SQLITE_PROTOCOL), Int(SQLITE_AUTH)
    ]
    private static let transientCocoaCodes: Set<Int> = [
        NSFileLockingError, NSFileReadNoPermissionError, NSFileWriteNoPermissionError,
        NSFileWriteOutOfSpaceError, NSFileWriteVolumeReadOnlyError,
        134090, // NSPersistentStoreTimeoutError
        134120  // NSMigrationCancelledError
    ]
    private static let transientPOSIXCodes: Set<Int> = [
        Int(EPERM), Int(EIO), Int(ENOMEM), Int(EACCES), Int(EBUSY), Int(ENOSPC), Int(EROFS), Int(EAGAIN)
    ]
    private static let transientPhrases = [
        "database is locked", "database table is locked", "database or disk is full",
        "no space left on device", "out of space", "attempt to write a readonly database"
    ]
    private static let corruptionPhrases = [
        "database disk image is malformed", "file is not a database", "malformed database schema",
        "sqlite_corrupt", "sqlite_notadb"
    ]
    private static let sqliteMagic = Data("SQLite format 3\0".utf8)

    private static func embeddedSQLiteBaseCode(in nsError: NSError) -> Int? {
        (nsError.userInfo["NSSQLiteErrorDomain"] as? NSNumber).map { $0.intValue & 0xFF }
    }

    private static func isSQLiteCorruptionCode<T: BinaryInteger>(_ code: T) -> Bool {
        let base = Int(code) & 0xFF
        return base == Int(SQLITE_CORRUPT) || base == Int(SQLITE_NOTADB)
    }

    private static func isTransientOrEnvironmentalError(_ nsError: NSError) -> Bool {
        if let baseCode = embeddedSQLiteBaseCode(in: nsError), transientSQLiteBaseCodes.contains(baseCode) {
            return true
        }
        switch nsError.domain {
        case NSCocoaErrorDomain where transientCocoaCodes.contains(nsError.code): return true
        case NSPOSIXErrorDomain where transientPOSIXCodes.contains(nsError.code): return true
        case "NSSQLiteErrorDomain" where transientSQLiteBaseCodes.contains(nsError.code & 0xFF): return true
        default: break
        }
        let combinedMessage = errorDiagnosticText(nsError)
        return transientPhrases.contains(where: { combinedMessage.contains($0) })
    }

    private static func isExplicitCorruptionError(_ nsError: NSError) -> Bool {
        if let baseCode = embeddedSQLiteBaseCode(in: nsError), isSQLiteCorruptionCode(baseCode) {
            return true
        }
        if nsError.domain == "NSSQLiteErrorDomain", isSQLiteCorruptionCode(nsError.code) {
            return true
        }
        let combinedMessage = errorDiagnosticText(nsError)
        return corruptionPhrases.contains(where: { combinedMessage.contains($0) })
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
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return false }

        do {
            let handle = try FileHandle(forReadingFrom: storeURL)
            defer { try? handle.close() }
            // Empty 0-byte placeholder file is not confirmed corruption.
            guard let header = try handle.read(upToCount: sqliteMagic.count), !header.isEmpty else { return false }
            if header != sqliteMagic { return true }
        } catch {
            // Permission or file lock error while probing header: treat as non-corrupt.
            return false
        }

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let db { sqlite3_close_v2(db) } }
        if isSQLiteCorruptionCode(openRC) { return true }
        guard openRC == SQLITE_OK, let db else { return false }

        sqlite3_busy_timeout(db, 100)

        var stmt: OpaquePointer?
        defer { if let stmt { sqlite3_finalize(stmt) } }
        let prepRC = sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &stmt, nil)
        if isSQLiteCorruptionCode(prepRC) { return true }
        guard prepRC == SQLITE_OK, let prepared = stmt else { return false }

        let stepRC = sqlite3_step(prepared)
        if isSQLiteCorruptionCode(stepRC) { return true }
        if stepRC == SQLITE_ROW {
            let verdict = sqlite3_column_text(prepared, 0).map { String(cString: $0) } ?? ""
            return verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "ok"
        }
        return false
    }

    @MainActor
    static func makeContainer(defaults: UserDefaults = .standard) -> Result {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false, cloudKitDatabase: .none)
        let protectedAvailable = UIApplication.shared.isProtectedDataAvailable

        if !protectedAvailable {
            logger.warning("Protected data unavailable during container init; entering non-destructive recovery container.")
            return fallbackRecoveryResult(
                schema: schema,
                notice: String(localized: "请解锁设备。受保护的数据可用后，将自动重新打开本地数据库。")
            )
        }

        let indexURL = SearchIndexRuntime.defaultDatabaseURL()
        do {
            try restoreInterruptedArchive(at: configuration.url, indexURL: indexURL)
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

        if initialError is LegacyStoreMigration.Failure {
            return fallbackRecoveryResult(schema: schema, notice: String(localized: "数据库升级未完成，原有数据已保留。请检查存储空间或更新 App 后重试。"))
        }

        guard shouldRebuildCorruptedStore(
            after: initialError,
            storeURL: configuration.url,
            isProtectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
        ) else {
            logger.warning("Store open failed without confirmed corruption; preserving the on-disk store.")
            return fallbackRecoveryResult(
                schema: schema,
                notice: String(localized: "数据库可能正被占用、权限受限或存储空间不足。请检查设备存储空间后重试。")
            )
        }

        // Confirmed corruption: atomically archive all store files first.
        // If backup fails, never overwrite the unarchived user database.
        let backupFolder: URL
        do {
            guard let indexURL else { throw CocoaError(.fileNoSuchFile) }
            backupFolder = try backupStoreFiles(at: configuration.url, indexURL: indexURL)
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

        do {
            let container = try open(schema: schema, configuration: configuration)
            DataSeeder.resetSeedFlagsForRebuiltStore(in: defaults)
            resetSyncAfterStoreRebuild(in: defaults)
            defaults.set(notice, forKey: pendingRebuildNoticeKey)
            Task { await SearchIndexer.shared.attach(container: container) }
            return Result(container: container, startupNotice: notice)
        } catch {
            logger.fault("Failed to recreate store: \(String(describing: error), privacy: .public)")
        }

        return fallbackRecoveryResult(
            schema: schema,
            notice: notice
        )
    }

    @MainActor
    static func resetSyncAfterStoreRebuild(in defaults: UserDefaults) {
        CloudSyncRuntime.resetAllAfterStoreRebuild(in: defaults)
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
        let plan = try LegacyStoreMigration.prepareIfNeeded(configuration)
        let container = try ModelContainer(
            for: schema, migrationPlan: plan,
            configurations: [configuration]
        )
        try LegacyStoreMigration.completeIfNeeded(in: container, configuration: configuration)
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

    private static func indexFiles(at index: URL?) -> [URL] {
        guard let index else { return [] }
        return ["", "-wal", "-shm", "-journal"].map {
            index.deletingLastPathComponent().appendingPathComponent(index.lastPathComponent + $0)
        }
    }

    /// A marker is written before moving anything so a restart cannot create a blank database
    /// alongside a WAL or external storage left behind by an interrupted rollback.
    static func restoreInterruptedArchive(at store: URL, indexURL: URL? = nil,
                                          move: (URL, URL) throws -> Void = FileManager.default.moveItem(at:to:)) throws {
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
            let indexPaths = indexFiles(at: indexURL)
            for file in files {
                let target = indexPaths.first { $0.lastPathComponent == file.lastPathComponent }
                    ?? store.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: target.path) {
                    // Keep the regenerated file beside its destination, outside the retry set.
                    let conflict = target.deletingLastPathComponent()
                        .appendingPathComponent("RecoveryConflict-" + UUID().uuidString, isDirectory: true)
                    try fm.createDirectory(at: conflict, withIntermediateDirectories: false)
                    try move(target, conflict.appendingPathComponent(target.lastPathComponent))
                }
                try move(file, target)
            }
            try fm.removeItem(at: marker)
            try? fm.removeItem(at: folder) // All archived files have been restored.
        } catch {
            throw IncompleteArchive(folder: folder)
        }
    }

    static func backupStoreFiles(at storeURL: URL, indexURL: URL? = nil,
                                 move: (URL, URL) throws -> Void = FileManager.default.moveItem(at:to:)) throws -> URL {
        let fm = FileManager.default
        try restoreInterruptedArchive(at: storeURL, indexURL: indexURL, move: move)
        let directory = storeURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = directory.appendingPathComponent("StoreBackup-\(stamp)-\(UUID().uuidString)", isDirectory: true)
        let name = storeURL.lastPathComponent
        let candidates = [name, name + "-wal", name + "-shm", name + "-journal", ".\(storeURL.deletingPathExtension().lastPathComponent)_SUPPORT"]
        // Move the old FTS/RAG store under the same rollback marker before opening a
        // replacement SwiftData database. A deferred reset could race the first query.
        let indexes = indexFiles(at: indexURL)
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
            // The index may be in app-local Application Support while SwiftData uses an App Group.
            for index in indexes {
                do {
                    _ = try fm.attributesOfItem(atPath: index.path)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    continue
                }
                try move(index, folder.appendingPathComponent(index.lastPathComponent))
            }
            try fm.removeItem(at: marker)
            return folder
        } catch {
            try restoreInterruptedArchive(at: storeURL, indexURL: indexURL, move: move)
            throw error
        }
    }
}
