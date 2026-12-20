import Foundation
import SwiftData

enum SyncEntityKind: String, Codable, Hashable, CaseIterable, Sendable {
    case conversation
    case memory
    case book
    case preset
    case personaProfile
    case provider
    case readingAnnotation

    var retainsDeletionIndefinitely: Bool { self == .conversation || self == .memory }

    func retainsDeletion(at date: Date, cutoff: Date) -> Bool {
        retainsDeletionIndefinitely || date >= cutoff
    }
}

struct SyncTombstoneKey: Hashable, Sendable {
    let kind: SyncEntityKind
    let id: UUID
}

struct SyncTombstone: Codable, Hashable, Sendable {
    var kind: SyncEntityKind
    var id: UUID
    var deletedAt: Date

    // Older clients still read deletedAt through their ISO-8601 decoder (whole seconds).
    fileprivate struct StoredFields: Codable {
        var kind: String
        var id: UUID
        var deletedAt: Date
        var preciseDeletedAt: Double?

        var date: Date {
            guard let preciseDeletedAt, preciseDeletedAt.isFinite,
                  abs(preciseDeletedAt - deletedAt.timeIntervalSince1970) < 1 else { return deletedAt }
            return Date(timeIntervalSince1970: preciseDeletedAt)
        }
    }

    init(kind: SyncEntityKind, id: UUID, deletedAt: Date) {
        self.kind = kind
        self.id = id
        self.deletedAt = deletedAt
    }

    init(from decoder: Decoder) throws {
        let fields = try StoredFields(from: decoder)
        guard let kind = SyncEntityKind(rawValue: fields.kind) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown deletion kind"))
        }
        self.init(kind: kind, id: fields.id, deletedAt: fields.date)
    }

    func encode(to encoder: Encoder) throws {
        let seconds = deletedAt.timeIntervalSince1970
        try StoredFields(kind: kind.rawValue, id: id, deletedAt: deletedAt,
                         preciseDeletedAt: seconds.rounded(.down) == seconds ? nil : seconds).encode(to: encoder)
    }

    var key: SyncTombstoneKey {
        SyncTombstoneKey(kind: kind, id: id)
    }
}

/// Sync-only marker. Seconds preserve ordering across two actions within one ISO-8601 second.
struct SyncRestoration: Codable, Hashable, Sendable {
    let kind: SyncEntityKind
    let id: UUID
    let restoredTimestamp: Double

    init(key: SyncTombstoneKey, at date: Date) {
        kind = key.kind
        id = key.id
        restoredTimestamp = date.timeIntervalSince1970
    }

    var key: SyncTombstoneKey { .init(kind: kind, id: id) }
    var restoredAt: Date { Date(timeIntervalSince1970: restoredTimestamp) }
}

/// Controls how `BackupService.apply` handles deletion tombstones.
/// - `.ignore`: Manual backup restores must be able to bring back previously deleted items;
///   any restored item clears its stale local tombstone so subsequent syncs keep it.
/// - `.enforce`: Multi-device sync merges tombstones, prevents resurrecting deleted items,
///   and propagates deletions to locally present items older than `deletedAt`.
enum SyncTombstonePolicy {
    case ignore
    case enforce(SyncTombstoneStore)
}

/// Sidecar store tracking entity deletions across devices without modifying frozen SwiftData schemas.
final class SyncTombstoneStore: @unchecked Sendable {
    static let shared = SyncTombstoneStore()

    static let retentionInterval: TimeInterval = 180 * 24 * 3600
    static let maximumEntries = 10_000

    private let lock = NSLock()
    let profileBaselines: SyncProfileBaselineStore
    private let fileURL: URL?
    private var inMemory: [SyncTombstoneKey: Date] = [:]
    private var hasLoadedFromDisk = false
    private var inMemoryRestorations: [SyncTombstoneKey: Date] = [:]

    init(fileURL: URL? = SyncTombstoneStore.defaultFileURL()) {
        self.fileURL = fileURL
        self.profileBaselines = SyncProfileBaselineStore(tombstonesURL: fileURL)
    }

    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("sync-tombstones.json")
    }

    func recordDeletion(kind: SyncEntityKind, id: UUID, at date: Date = Date()) throws {
        try recordDeletions(kind: kind, ids: [id], at: date)
    }

    func recordDeletions(kind: SyncEntityKind, ids: [UUID], at date: Date = Date()) throws {
        guard !ids.isEmpty else { return }
        try lock.withLock {
            var map = try readableMapLocked(now: date)
            var mutated = false
            for id in ids {
                let key = SyncTombstoneKey(kind: kind, id: id)
                if let existing = map[key], existing >= date {
                    continue
                }
                map[key] = date
                mutated = true
            }
            if mutated {
                pruneLocked(&map, now: date)
                try persistLocked(map)
            }
        }
    }

    /// A pending database row may be acknowledged only after these bytes are on disk.
    func persistDeletions(_ deletions: [SyncTombstone]) throws {
        try lock.withLock {
            var map = try readableMapLocked(now: Date())
            for deletion in deletions {
                map[deletion.key] = max(map[deletion.key] ?? .distantPast, deletion.deletedAt)
            }
            pruneLocked(&map, now: Date())
            try persistLocked(map)
        }
    }

    func removeTombstone(kind: SyncEntityKind, id: UUID) throws {
        try removeTombstones([(kind, id)])
    }

    func removeTombstones(_ items: [(SyncEntityKind, UUID)]) throws {
        guard !items.isEmpty else { return }
        try lock.withLock {
            var map = try readableMapLocked(now: Date())
            var mutated = false
            for (kind, id) in items {
                if map.removeValue(forKey: SyncTombstoneKey(kind: kind, id: id)) != nil {
                    mutated = true
                }
            }
            if mutated {
                try persistLocked(map)
            }
        }
    }

    func latestDeletion(kind: SyncEntityKind, id: UUID, now: Date = Date()) -> Date? {
        lock.withLock {
            loadLocked(now: now)[SyncTombstoneKey(kind: kind, id: id)]
        }
    }

    func tombstoneMap(now: Date = Date()) -> [SyncTombstoneKey: Date] {
        lock.withLock {
            loadLocked(now: now)
        }
    }

    func readableMap(now: Date = Date()) throws -> [SyncTombstoneKey: Date] {
        try lock.withLock { try readableMapLocked(now: now) }
    }

    /// Keep explicit local restores newer than an old remote tombstone across all entity kinds,
    /// even when the restored item retains an older modification timestamp from backup.
    func readableRestorations() throws -> [SyncTombstoneKey: Date] {
        try lock.withLock { try readRestorationsLocked() }
    }

    func recordRestorations(_ items: [(SyncEntityKind, UUID)], now: Date = Date()) throws {
        guard !items.isEmpty else { return }
        try lock.withLock {
            var restored = try readRestorationsLocked()
            let deleted = try readableMapLocked(now: now)
            for (kind, id) in items {
                let key = SyncTombstoneKey(kind: kind, id: id)
                let afterDeletion = deleted[key]?.addingTimeInterval(0.001) ?? .distantPast
                restored[key] = max(restored[key] ?? .distantPast, max(now, afterDeletion))
            }
            try persistRestorationsLocked(restored, now: now)
        }
    }

    private func persistRestorationsLocked(_ values: [SyncTombstoneKey: Date], now: Date) throws {
        var restored = values
        pruneRestorationsLocked(&restored, now: now)
        if let fileURL {
            let file = fileURL.appendingPathExtension("restorations")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.makeEncoder().encode(Self.sortedList(from: restored)).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        inMemoryRestorations = restored
    }

    func activeRestorations(now: Date = Date()) throws -> [SyncRestoration] {
        try lock.withLock {
            var restored = try readRestorationsLocked()
            pruneRestorationsLocked(&restored, now: now)
            let deleted = try readableMapLocked(now: now)
            return Self.sortedList(from: restored).compactMap { item in
                guard item.deletedAt > (deleted[item.key] ?? .distantPast) else { return nil }
                return SyncRestoration(key: item.key, at: item.deletedAt)
            }
        }
    }

    /// Replaying a peer event must never advance its timestamp beyond a later local deletion.
    func mergeRestorations(_ events: [SyncRestoration], now: Date = Date()) throws {
        guard !events.isEmpty else { return }
        try lock.withLock {
            var restored = try readRestorationsLocked()
            var deleted = try readableMapLocked(now: now)
            var changed = false, removed = false
            for event in events where event.restoredAt > (deleted[event.key] ?? .distantPast) {
                if event.restoredAt > (restored[event.key] ?? .distantPast) {
                    restored[event.key] = event.restoredAt
                    changed = true
                }
                if deleted.removeValue(forKey: event.key) != nil { removed = true }
            }
            if changed { try persistRestorationsLocked(restored, now: now) }
            if removed { try persistLocked(deleted) }
        }
    }

    private func pruneRestorationsLocked(_ map: inout [SyncTombstoneKey: Date], now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retentionInterval)
        map = map.filter { $0.key.kind.retainsDeletion(at: $0.value, cutoff: cutoff) }
        if map.count > Self.maximumEntries {
            let expiring = map.filter { !$0.key.kind.retainsDeletionIndefinitely }
            let keepExpiring = max(0, Self.maximumEntries - (map.count - expiring.count))
            for expired in Self.sortedList(from: expiring).dropFirst(keepExpiring) {
                map.removeValue(forKey: expired.key)
            }
        }
        if map.count > Self.maximumEntries {
            for oldest in Self.sortedList(from: map).dropFirst(Self.maximumEntries) {
                map.removeValue(forKey: oldest.key)
            }
        }
    }

    private func readRestorationsLocked() throws -> [SyncTombstoneKey: Date] {
        guard let fileURL else { return inMemoryRestorations }
        do {
            let values = try Self.makeDecoder().decode([SyncTombstone].self, from: Data(contentsOf: fileURL.appendingPathExtension("restorations")))
            return Dictionary(values.map { ($0.key, $0.deletedAt) }, uniquingKeysWith: max)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return [:]
        }
    }

    func allTombstones(now: Date = Date()) throws -> [SyncTombstone] {
        Self.sortedList(from: try readableMap(now: now))
    }

    func count(now: Date = Date()) -> Int {
        tombstoneMap(now: now).count
    }

    @discardableResult
    func merge(_ incoming: [SyncTombstone], removing cleared: [SyncTombstoneKey] = [], now: Date = Date()) throws -> [SyncTombstone] {
        try lock.withLock {
            var map = try readableMapLocked(now: now)
            let cutoff = now.addingTimeInterval(-Self.retentionInterval)
            var mutated = false
            for item in incoming where item.kind.retainsDeletion(at: item.deletedAt, cutoff: cutoff) {
                if let existing = map[item.key], existing >= item.deletedAt {
                    continue
                }
                map[item.key] = item.deletedAt
                mutated = true
            }
            for key in cleared {
                if map.removeValue(forKey: key) != nil {
                    mutated = true
                }
            }
            if pruneLocked(&map, now: now) || mutated {
                try persistLocked(map)
            }
            return Self.sortedList(from: map)
        }
    }

    func clearAll() {
        lock.withLock {
            inMemory.removeAll()
            inMemoryRestorations.removeAll()
            hasLoadedFromDisk = true
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.removeItem(at: fileURL.appendingPathExtension("restorations"))
            }
        }
    }

    // MARK: - Persistence

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func sortedList(from map: [SyncTombstoneKey: Date]) -> [SyncTombstone] {
        map.map { SyncTombstone(kind: $0.key.kind, id: $0.key.id, deletedAt: $0.value) }
            .sorted { lhs, rhs in
                if lhs.deletedAt != rhs.deletedAt { return lhs.deletedAt > rhs.deletedAt }
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    private func readableMapLocked(now: Date) throws -> [SyncTombstoneKey: Date] {
        let map = loadLocked(now: now)
        guard fileURL == nil || hasLoadedFromDisk else { throw CocoaError(.fileReadUnknown) }
        return map
    }

    private func loadLocked(now: Date) -> [SyncTombstoneKey: Date] {
        if let fileURL, !hasLoadedFromDisk {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try Self.makeDecoder().decode([SyncTombstone.StoredFields].self, from: data)
                let diskMap = Dictionary(
                    decoded.compactMap { raw in
                        SyncEntityKind(rawValue: raw.kind).map { (SyncTombstoneKey(kind: $0, id: raw.id), raw.date) }
                    },
                    uniquingKeysWith: max
                )
                inMemory = diskMap
                hasLoadedFromDisk = true
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                hasLoadedFromDisk = true
            } catch {
                // Transient IO or file-protection error before first unlock: do NOT mark hasLoadedFromDisk
                // so a subsequent unlocked access still loads the persisted tombstones rather than wiping them.
                var fallback = inMemory
                _ = pruneLocked(&fallback, now: now)
                return fallback
            }
        }
        var map = inMemory
        _ = pruneLocked(&map, now: now)
        return map
    }

    private static let maximumIndefiniteEntries = 50_000

    @discardableResult
    private func pruneLocked(_ map: inout [SyncTombstoneKey: Date], now: Date) -> Bool {
        let initialCount = map.count
        let cutoff = now.addingTimeInterval(-Self.retentionInterval)
        map = map.filter { $0.key.kind.retainsDeletion(at: $0.value, cutoff: cutoff) }
        let expiring = map.filter { !$0.key.kind.retainsDeletionIndefinitely }
        if expiring.count > Self.maximumEntries {
            for expired in Self.sortedList(from: expiring).dropFirst(Self.maximumEntries) {
                map.removeValue(forKey: expired.key)
            }
        }
        let indefinite = map.filter { $0.key.kind.retainsDeletionIndefinitely }
        if indefinite.count > Self.maximumIndefiniteEntries {
            for oldest in Self.sortedList(from: indefinite).dropFirst(Self.maximumIndefiniteEntries) {
                map.removeValue(forKey: oldest.key)
            }
        }
        return map.count != initialCount
    }

    private func persistLocked(_ map: [SyncTombstoneKey: Date]) throws {
        try writeFile(map)
        inMemory = map
    }

    private func writeFile(_ map: [SyncTombstoneKey: Date]) throws {
        guard let fileURL else { return }
        let data = try Self.makeEncoder().encode(Self.sortedList(from: map))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
