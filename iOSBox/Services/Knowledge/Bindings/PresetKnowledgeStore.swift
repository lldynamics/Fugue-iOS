import Foundation

/// Persists optional reference knowledge-volume bindings and per-preset memory scopes
/// without altering frozen SwiftData SQLite schemas.
final class PresetKnowledgeStore: @unchecked Sendable {
    static let shared = PresetKnowledgeStore()
    // SwiftData save observers may synchronously read bindings on the committing thread.
    private let lock = NSRecursiveLock()
    private var inMemory: [String: [UUID]] = [:]
    private struct FileStamp: Equatable {
        let mtime: Date?
        let size: Int64
        let inode: UInt64
    }

    private var cachedBindings: [String: [UUID]]?
    private var cachedStamp: FileStamp?
    private var inMemoryPending: [String: [UUID]] = [:]
    private let fileURL: URL?
    let collectionStore: MemoryCollectionStore

    init(
        fileURL: URL? = PresetKnowledgeStore.defaultFileURL(),
        collectionStore: MemoryCollectionStore? = nil
    ) {
        self.fileURL = fileURL
        if let collectionStore {
            self.collectionStore = collectionStore
        } else if let fileURL {
            if fileURL == Self.defaultFileURL() {
                self.collectionStore = .shared
            } else {
                let siblingURL = fileURL.deletingLastPathComponent().appendingPathComponent("memory-collections.json")
                self.collectionStore = MemoryCollectionStore(fileURL: siblingURL, legacyPresetBindingsURL: fileURL)
            }
        } else {
            self.collectionStore = MemoryCollectionStore(fileURL: nil)
        }
    }

    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("preset-knowledge-bindings.json")
    }

    private func currentFileStamp(at url: URL) -> FileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return FileStamp(
            mtime: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        )
    }

    private func load() throws -> [String: [UUID]] {
        guard let fileURL else { return inMemory }
        let stamp = currentFileStamp(at: fileURL)
        if let cachedBindings, cachedStamp == stamp { return cachedBindings }
        cachedBindings = nil
        cachedStamp = nil
        do {
            let decoded = try JSONDecoder().decode([String: [UUID]].self, from: Data(contentsOf: fileURL))
            cachedBindings = decoded
            cachedStamp = stamp
            return decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            cachedBindings = [:]
            cachedStamp = nil
            return [:]
        }
    }

    func invalidateCache() {
        lock.withLock {
            cachedBindings = nil
            cachedStamp = nil
        }
    }

    func stripLegacyEntries(withPrefix prefix: String) {
        lock.withLock {
            guard var bindings = try? load() else { return }
            let legacyKeys = bindings.keys.filter { $0.hasPrefix(prefix) }
            guard !legacyKeys.isEmpty else { return }
            for key in legacyKeys { bindings.removeValue(forKey: key) }
            try? persist(bindings)
        }
    }

    func readableBindings() throws -> [String: [UUID]] { try lock.withLock { try load() } }
    func volumeIDs(for presetID: UUID) -> [UUID] { (try? readableBindings()[presetID.uuidString]) ?? [] }

    private func persist(_ bindings: [String: [UUID]]) throws {
        if let fileURL {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(bindings).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            cachedBindings = bindings
            cachedStamp = currentFileStamp(at: fileURL)
        } else { inMemory = bindings }
    }

    private func change(committing commit: () throws -> Void = {}, _ edit: (inout [String: [UUID]]) -> Void) throws {
        try lock.withLock {
            let previous = try load()
            var next = previous
            edit(&next)
            guard next != previous else { return try commit() }
            try persist(next)
            do { try commit() }
            catch { try persist(previous); throw error }
        }
    }

    private static func bounded(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return Array(ids.filter { seen.insert($0).inserted }.prefix(12))
    }

    private func updatePending(_ edit: (inout [String: [UUID]]) -> Void) {
        let previous = pendingRestores()
        var next = previous
        edit(&next)
        if next != previous { savePendingRestores(next) }
    }

    func setVolumeIDs(_ ids: [UUID], for presetID: UUID, committing commit: () throws -> Void = {}) throws {
        try change(committing: { try commit(); updatePending { $0.removeValue(forKey: presetID.uuidString) } }) {
            $0[presetID.uuidString] = Self.bounded(ids)
        }
    }

    static func memoryKey(_ presetID: UUID) -> String { "memory." + presetID.uuidString }

    func setBindings(volumes: [UUID], memories: Set<UUID>?, for id: UUID, commit: () throws -> Void) throws {
        try change(committing: { try commit(); updatePending { $0.removeValue(forKey: id.uuidString); $0.removeValue(forKey: Self.memoryKey(id)) } }) {
            $0[id.uuidString] = Self.bounded(volumes)
            $0[Self.memoryKey(id)] = memories.map { $0.sorted { $0.uuidString < $1.uuidString } }
        }
    }

    func memoryCollections() throws -> [NamedMemoryCollection] {
        try collectionStore.collections()
    }

    @discardableResult
    func saveMemoryCollection(name: String, memoryIDs: Set<UUID>) throws -> NamedMemoryCollection {
        try collectionStore.save(name: name, memoryIDs: memoryIDs)
    }

    func renameMemoryCollection(_ id: UUID, to name: String) throws {
        try collectionStore.rename(id, to: name)
    }

    func deleteMemoryCollection(_ id: UUID) throws {
        try collectionStore.delete(id)
    }

    func removeFromMemoryCollections(_ ids: Set<UUID>) throws {
        try collectionStore.removeMemories(ids)
    }

    func restoreMemoryCollections(_ incoming: [NamedMemoryCollection], survivingIDs: Set<UUID>) throws -> Int {
        try collectionStore.restore(incoming, survivingIDs: survivingIDs)
    }

    private var pendingRestoresKey: String? {
        fileURL.map { "com.iosbox.pendingKnowledgeRestore.\(UUID(contentOf: Data($0.path.utf8)))" }
    }

    private func pendingRestores() -> [String: [UUID]] {
        guard let key = pendingRestoresKey else { return inMemoryPending }
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: [UUID]].self, from: data)) ?? [:]
    }

    private func savePendingRestores(_ pending: [String: [UUID]]) {
        guard let key = pendingRestoresKey else { inMemoryPending = pending; return }
        if pending.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: key) }
    }

    func restoreNewBindings(_ inserted: [UUID: [UUID]], memories: [UUID: [UUID]] = [:], retrying presetIDs: [UUID]) throws {
        try lock.withLock {
            var pending = pendingRestores()
            for (id, volumes) in inserted { pending[id.uuidString] = volumes.isEmpty ? nil : Self.bounded(volumes) }
            for (id, memoryIDs) in memories { pending[Self.memoryKey(id)] = Array(memoryIDs.prefix(PersonalMemory.maximumCount)) }
            savePendingRestores(pending)
            let selected = presetIDs.flatMap { [$0.uuidString, Self.memoryKey($0)] }.filter { pending[$0] != nil }
            guard !selected.isEmpty else { return }
            var bindings = try load()
            for id in selected where bindings[id] == nil { bindings[id] = pending[id] }
            try persist(bindings)
            for id in selected { pending.removeValue(forKey: id) }
            savePendingRestores(pending)
        }
    }

    private static func stripVolume(_ volumeID: UUID, from dict: inout [String: [UUID]]) {
        for key in Array(dict.keys) where !key.hasPrefix("memory.") { dict[key]?.removeAll { $0 == volumeID } }
    }

    func removeVolume(_ volumeID: UUID, committing commit: () throws -> Void = {}) throws {
        try change(committing: { try commit(); updatePending { Self.stripVolume(volumeID, from: &$0) } }) {
            Self.stripVolume(volumeID, from: &$0)
        }
    }

    /// Recheck the file under the same lock. Only an explicitly confirmed, undecodable file is archived.
    func preserveDamagedLibrary() throws {
        try lock.withLock {
            guard let fileURL else { return }
            do { _ = try load() }
            catch is DecodingError {
                let archive = fileURL.deletingLastPathComponent().appendingPathComponent("preset-knowledge-damaged-\(UUID().uuidString).json")
                try FileManager.default.moveItem(at: fileURL, to: archive)
                cachedBindings = nil
                cachedStamp = nil
            }
        }
    }
}

extension AssistantPreset {
    var knowledgeVolumeIDs: [UUID] { PresetKnowledgeStore.shared.volumeIDs(for: id) }
}
