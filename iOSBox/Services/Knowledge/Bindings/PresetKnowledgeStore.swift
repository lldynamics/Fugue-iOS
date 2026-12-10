import Foundation

/// A named selection stores IDs only. Applying it copies the currently enabled IDs into the caller's scope.
struct NamedMemoryCollection: Identifiable, Codable, Equatable, Sendable {
    let id: UUID; var name: String; var memoryIDs: [UUID]
    static let maximumNameLength = 120
    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= Self.maximumNameLength && Set(memoryIDs).count == memoryIDs.count
    }

    func selection(among enabledIDs: Set<UUID>) -> Set<UUID> { enabledIDs.intersection(memoryIDs) }

    // The original file also carries preset UUIDs and memory.<preset UUID>. Older
    // readers ignore these keys and preserve them when editing an unrelated binding.
    fileprivate static let prefix = "memory.collection."
    fileprivate var bindingKey: String { Self.prefix + id.uuidString + "." + name }

    fileprivate static func parse(_ key: String, members: [UUID]) -> Self? {
        guard key.hasPrefix(prefix) else { return nil }
        let parts = key.dropFirst(prefix.count).split(separator: ".", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { return nil }
        return Self(id: id, name: String(parts[1]), memoryIDs: members)
    }

    fileprivate static func find(_ id: UUID, in bindings: [String: [UUID]]) -> (key: String, collection: Self)? {
        for (key, members) in bindings {
            if let collection = parse(key, members: members), collection.id == id { return (key, collection) }
        }
        return nil
    }

    static func read(_ bindings: [String: [UUID]]) -> [Self] {
        bindings.compactMap { parse($0.key, members: $0.value) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }
}

/// Persists optional reference knowledge-volume bindings, per-preset memory scopes, and named
/// memory collections without altering frozen SwiftData SQLite schemas.
final class PresetKnowledgeStore: @unchecked Sendable {
    static let shared = PresetKnowledgeStore()
    // SwiftData save observers may synchronously read bindings on the committing thread.
    private let lock = NSRecursiveLock()
    private var inMemory: [String: [UUID]] = [:]
    private var inMemoryPending: [String: [UUID]] = [:]
    private let fileURL: URL?

    init(fileURL: URL? = PresetKnowledgeStore.defaultFileURL()) { self.fileURL = fileURL }

    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("preset-knowledge-bindings.json")
    }

    private func load() throws -> [String: [UUID]] {
        guard let fileURL else { return inMemory }
        do { return try JSONDecoder().decode([String: [UUID]].self, from: Data(contentsOf: fileURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    func readableBindings() throws -> [String: [UUID]] { try lock.withLock { try load() } }
    func volumeIDs(for presetID: UUID) -> [UUID] { (try? readableBindings()[presetID.uuidString]) ?? [] }

    private func persist(_ bindings: [String: [UUID]]) throws {
        if let fileURL {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(bindings).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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

    func memoryCollections() throws -> [NamedMemoryCollection] { NamedMemoryCollection.read(try readableBindings()) }

    @discardableResult
    func saveMemoryCollection(name: String, memoryIDs: Set<UUID>) throws -> NamedMemoryCollection {
        let collection = NamedMemoryCollection(
            id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            memoryIDs: memoryIDs.sorted { $0.uuidString < $1.uuidString }
        )
        guard collection.isValid else { throw BackupError.unrecognizedFormat }
        try change { $0[collection.bindingKey] = collection.memoryIDs }
        return collection
    }

    func renameMemoryCollection(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= NamedMemoryCollection.maximumNameLength else { throw BackupError.unrecognizedFormat }
        try change { bindings in
            guard let found = NamedMemoryCollection.find(id, in: bindings) else { return }
            var renamed = found.collection
            renamed.name = trimmed
            bindings.removeValue(forKey: found.key)
            bindings[renamed.bindingKey] = renamed.memoryIDs
        }
    }

    func deleteMemoryCollection(_ id: UUID) throws {
        try change { bindings in
            if let found = NamedMemoryCollection.find(id, in: bindings) { bindings.removeValue(forKey: found.key) }
        }
    }

    func removeFromMemoryCollections(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try change { bindings in
            for key in Array(bindings.keys) where key.hasPrefix(NamedMemoryCollection.prefix) { bindings[key]?.removeAll { ids.contains($0) } }
        }
    }

    func restoreMemoryCollections(_ incoming: [NamedMemoryCollection], survivingIDs: Set<UUID>) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        var added = 0
        try change { bindings in
            var known = Set(bindings.keys.compactMap { NamedMemoryCollection.parse($0, members: [])?.id })
            for group in incoming where known.insert(group.id).inserted {
                bindings[group.bindingKey] = group.memoryIDs.filter { survivingIDs.contains($0) }
                added += 1
            }
        }
        return added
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
            }
        }
    }
}

extension AssistantPreset {
    var knowledgeVolumeIDs: [UUID] { PresetKnowledgeStore.shared.volumeIDs(for: id) }
}
