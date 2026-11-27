import Foundation

/// The last remote values actually read or written by this device. Keep only field digests
/// so prompts, reference material and personal profiles are not duplicated on disk.
struct SyncProfileBaseline: Codable {
    typealias Fields = [String: UUID]
    var presets: [UUID: Fields] = [:]
    var people: [UUID: Fields] = [:]

    init() {}

    init(archive: BackupArchive) throws {
        for preset in archive.presets { presets[preset.id] = try Self.digests(of: preset) }
        for person in archive.personaProfiles ?? [] { people[person.id] = try Self.digests(of: person.portableProfile) }
    }

    private static func fields<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoded = try JSONEncoder().encode(value)
        guard let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw BackupError.unrecognizedFormat
        }
        return fields
    }

    private static func digest(_ json: Any) throws -> UUID {
        UUID(contentOf: try JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed, .sortedKeys]))
    }

    private static func digests<T: Encodable>(of value: T) throws -> Fields {
        try fields(value).mapValues(digest)
    }

    static func conflictID<T: Encodable>(for version: T) throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return UUID(contentOf: Data("fugue-sync-conflict-v1".utf8) + (try encoder.encode(version)))
    }

    /// A missing optional field is a value, too (notably nil vs an explicitly empty memory scope).
    static func merged<T: Codable>(_ local: T, incoming: T, base: Fields?) throws -> T? {
        var result = try fields(local)
        let remote = try fields(incoming)
        for key in Set(result.keys).union(remote.keys) {
            let localDigest = try result[key].map(digest)
            let remoteDigest = try remote[key].map(digest)
            guard localDigest != remoteDigest else { continue }
            guard let base else { return nil }
            if localDigest == base[key] {
                result[key] = remote[key]
            } else if remoteDigest != base[key] {
                return nil
            }
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: result))
    }
}

final class SyncProfileBaselineStore {
    private let prefix: URL?
    private var memory: [String: SyncProfileBaseline] = [:]

    init(tombstonesURL: URL?) { prefix = tombstonesURL }

    private func file(for scope: String) -> URL? {
        prefix?.appendingPathExtension("profile-baseline-" + UUID(contentOf: Data(scope.utf8)).uuidString)
    }

    @MainActor func read(scope: String) throws -> SyncProfileBaseline {
        guard let file = file(for: scope) else { return memory[scope] ?? SyncProfileBaseline() }
        do { return try JSONDecoder().decode(SyncProfileBaseline.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return SyncProfileBaseline() }
    }

    @MainActor func record(_ baseline: SyncProfileBaseline, scope: String) throws {
        guard let file = file(for: scope) else { memory[scope] = baseline; return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(baseline).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
