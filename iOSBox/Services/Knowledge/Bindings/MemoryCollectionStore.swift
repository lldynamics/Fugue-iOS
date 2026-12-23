import Foundation

/// A named selection stores IDs only. Applying it copies the currently enabled IDs into the caller's scope.
struct NamedMemoryCollection: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var memoryIDs: [UUID]
    static let maximumNameLength = 120

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name.count <= Self.maximumNameLength
            && Set(memoryIDs).count == memoryIDs.count
    }

    func selection(among enabledIDs: Set<UUID>) -> Set<UUID> {
        enabledIDs.intersection(memoryIDs)
    }

    // Legacy prefix used before memory collections moved out of `preset-knowledge-bindings.json`.
    static let legacyPrefix = "memory.collection."

    static func parseLegacy(_ key: String, members: [UUID]) -> Self? {
        guard key.hasPrefix(legacyPrefix) else { return nil }
        let parts = key.dropFirst(legacyPrefix.count).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { return nil }
        let item = Self(id: id, name: String(parts[1]), memoryIDs: members)
        return item.isValid ? item : nil
    }

    static func readLegacy(_ bindings: [String: [UUID]]) -> [Self] {
        sorted(bindings.compactMap { parseLegacy($0.key, members: $0.value) })
    }

    static func sorted(_ items: [Self]) -> [Self] {
        items.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }
}

/// Dedicated persistence store for user-defined `NamedMemoryCollection` snapshots, decoupled from
/// `PresetKnowledgeStore` while transparently migrating legacy entries from `preset-knowledge-bindings.json`.
final class MemoryCollectionStore: @unchecked Sendable {
    static let shared = MemoryCollectionStore()

    private let lock = NSRecursiveLock()
    private var inMemory: [NamedMemoryCollection] = []
    private let fileURL: URL?
    private let legacyPresetBindingsURL: URL?

    init(
        fileURL: URL? = MemoryCollectionStore.defaultFileURL(),
        legacyPresetBindingsURL: URL? = PresetKnowledgeStore.defaultFileURL()
    ) {
        self.fileURL = fileURL
        self.legacyPresetBindingsURL = fileURL == nil ? nil : legacyPresetBindingsURL
    }

    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("memory-collections.json")
    }

    private func loadLocked() throws -> [NamedMemoryCollection] {
        guard let fileURL else { return NamedMemoryCollection.sorted(inMemory) }
        do {
            let decoded = try JSONDecoder().decode([NamedMemoryCollection].self, from: Data(contentsOf: fileURL))
            return NamedMemoryCollection.sorted(decoded)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard let legacyURL = legacyPresetBindingsURL else { return [] }
            let data: Data
            do { data = try Data(contentsOf: legacyURL) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
            let bindings = try JSONDecoder().decode([String: [UUID]].self, from: data)
            let entries = bindings.filter { NamedMemoryCollection.parseLegacy($0.key, members: $0.value) != nil }
            let migrated = NamedMemoryCollection.readLegacy(entries)
            guard !migrated.isEmpty else { return [] }
            guard Set(migrated.map(\.id)).count == migrated.count else { throw BackupError.conflictingIDs }
            try persistLocked(migrated)
            let saved = try JSONDecoder().decode([NamedMemoryCollection].self, from: Data(contentsOf: fileURL))
            guard saved == migrated else { throw BackupError.storageUnavailable }
            stripLegacyEntriesIfPossible(entries, at: legacyURL)
            return saved
        }
    }

    private func persistLocked(_ collections: [NamedMemoryCollection]) throws {
        let ordered = NamedMemoryCollection.sorted(collections)
        if let fileURL {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(ordered).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            inMemory = ordered
        }
    }

    private func stripLegacyEntriesIfPossible(_ entries: [String: [UUID]], at legacyURL: URL) {
        if let defaultURL = PresetKnowledgeStore.defaultFileURL(),
           legacyURL.standardizedFileURL == defaultURL.standardizedFileURL {
            PresetKnowledgeStore.shared.stripLegacyEntries(entries)
            return
        }
        guard let data = try? Data(contentsOf: legacyURL),
              var bindings = try? JSONDecoder().decode([String: [UUID]].self, from: data) else {
            return
        }
        let legacyKeys = entries.keys.filter { bindings[$0] == entries[$0] }
        guard !legacyKeys.isEmpty else { return }
        for key in legacyKeys { bindings.removeValue(forKey: key) }
        if let encoded = try? JSONEncoder().encode(bindings) {
            try? encoded.write(to: legacyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func change(_ edit: (inout [NamedMemoryCollection]) -> Void) throws {
        try lock.withLock {
            let previous = try loadLocked()
            var next = previous
            edit(&next)
            let orderedPrevious = NamedMemoryCollection.sorted(previous)
            let orderedNext = NamedMemoryCollection.sorted(next)
            guard orderedNext != orderedPrevious else { return }
            try persistLocked(orderedNext)
        }
    }

    func collections() throws -> [NamedMemoryCollection] {
        try lock.withLock { try loadLocked() }
    }

    @discardableResult
    func save(name: String, memoryIDs: Set<UUID>) throws -> NamedMemoryCollection {
        let collection = NamedMemoryCollection(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            memoryIDs: memoryIDs.sorted { $0.uuidString < $1.uuidString }
        )
        guard collection.isValid else { throw BackupError.unrecognizedFormat }
        try change { $0.append(collection) }
        return collection
    }

    func rename(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= NamedMemoryCollection.maximumNameLength else {
            throw BackupError.unrecognizedFormat
        }
        try change { items in
            guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
            items[idx].name = trimmed
        }
    }

    func delete(_ id: UUID) throws {
        try change { items in
            items.removeAll { $0.id == id }
        }
    }

    func removeMemories(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try change { items in
            for idx in items.indices {
                items[idx].memoryIDs.removeAll { ids.contains($0) }
            }
        }
    }

    func restore(_ incoming: [NamedMemoryCollection], survivingIDs: Set<UUID>) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        var added = 0
        try change { items in
            var known = Set(items.map(\.id))
            for group in incoming where known.insert(group.id).inserted {
                let filtered = NamedMemoryCollection(
                    id: group.id,
                    name: group.name,
                    memoryIDs: group.memoryIDs.filter { survivingIDs.contains($0) }
                )
                items.append(filtered)
                added += 1
            }
        }
        return added
    }
}
