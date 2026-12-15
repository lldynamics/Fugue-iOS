import Foundation

/// Confined to one serial queue. A cached section holds its array so a mutation
/// detaches Swift's copy-on-write storage before another save can reuse the encoded bytes.
final class CoachHistoryWriter {
    private struct Section<Record: Encodable> {
        var records: [Record] = []
        var encoded: [Data] = []

        func sharesStorage(with input: [Record]) -> Bool {
            guard !encoded.isEmpty, records.count == input.count else { return false }
            return records.withUnsafeBufferPointer { previous in
                input.withUnsafeBufferPointer { current in previous.baseAddress == current.baseAddress }
            }
        }
    }

    private var paused = Section<EnglishDailyLesson>()
    private var journal = Section<EnglishStudyLogEntry>()
    private var cards = Section<CoachReviewCard>()
    private var sessions = Section<CoachPracticeSession>()

    static func readHistory(from url: URL) throws -> CoachPersistedState {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CoachPersistedState.self, from: data)
    }

    private struct Metadata: Encodable {
        let state: CoachPersistedState

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CoachPersistedState.CodingKeys.self)
            try state.encodeMetadata(into: &container)
        }
    }

    /// Writes the same JSON object used by older installations. Encode one history record
    /// at a time so an import need not allocate another encoded copy of the merged history.
    func writeHistory(_ state: CoachPersistedState, to url: URL,
                      editedSession: (previous: [CoachPracticeSession], id: UUID)? = nil) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var header = try encoder.encode(Metadata(state: state))
        // The keyed metadata object is nonempty. Append the history arrays before its closing brace.
        header.removeLast()
        let files = FileManager.default
        let temporaryDirectory = try files.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: url,
            create: true
        )
        defer { try? files.removeItem(at: temporaryDirectory) }
        let staging = temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        try header.write(to: staging, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        let file = try FileHandle(forWritingTo: staging)
        defer { try? file.close() }
        try file.seekToEnd()

        var buffer = Data()
        func flush() throws {
            try file.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: false)
        }
        func appendArray<T>(_ records: [T], key: CoachPersistedState.CodingKeys, cache: inout Section<T>,
                            previous: [T]? = nil, changedIndex: Int? = nil) throws {
            let reusable = cache.sharesStorage(with: records)
                || (changedIndex != nil && previous.map { cache.sharesStorage(with: $0) } == true)
            let old = reusable ? cache.encoded : []
            var next: [Data] = []
            var cachedBytes = 0
            buffer.append(contentsOf: ",\"\(key.rawValue)\":[".utf8)
            for (index, record) in records.enumerated() {
                if index > 0 { buffer.append(UInt8(ascii: ",")) }
                let bytes = old.indices.contains(index) && index != changedIndex ? old[index] : try encoder.encode(record)
                buffer.append(bytes)
                // Limit retained encodings independently of the streaming file buffer.
                if index == next.count, index < 1024, bytes.count <= 1024 * 1024 - cachedBytes {
                    next.append(bytes)
                    cachedBytes += bytes.count
                }
                if buffer.count >= 64 * 1024 { try flush() }
            }
            cache = next.isEmpty ? Section() : Section(records: records, encoded: next)
            buffer.append(UInt8(ascii: "]"))
        }
        try appendArray(state.pausedLessons, key: .pausedLessons, cache: &paused)
        try appendArray(state.journalEntries, key: .journalEntries, cache: &journal)
        try appendArray(state.reviewCards, key: .reviewCards, cache: &cards)
        // syncRealtimeLines replaces just one session in place. Reuse the other records
        // only if its pre-edit array is exactly the array we encoded on the last save.
        let changedIndex = editedSession.flatMap { edit in state.freePracticeSessions.firstIndex { $0.id == edit.id } }
        try appendArray(state.freePracticeSessions, key: .freePracticeSessions, cache: &sessions,
                        previous: editedSession?.previous, changedIndex: changedIndex)
        buffer.append(UInt8(ascii: "}"))
        try file.write(contentsOf: buffer)
        try file.close()
        guard rename(staging.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// All disk access to the cached writer, including saves from ordinary edits, is
/// ordered on this queue. No operation on the queue waits for the main actor.
final class CoachHistoryStorage: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Fugue.CoachHistory", qos: .utility)
    private var writer = CoachHistoryWriter()
    private var lastError: Error?

    typealias SessionEdit = (previous: [CoachPracticeSession], id: UUID)

    private func write(_ state: CoachPersistedState, to url: URL, edit: SessionEdit?) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writer.writeHistory(state, to: url, editedSession: edit)
            lastError = nil
        } catch {
            writer = CoachHistoryWriter()
            lastError = error
            throw error
        }
    }

    func save(_ state: CoachPersistedState, to url: URL, edit: SessionEdit?) throws {
        try queue.sync { try write(state, to: url, edit: edit) }
    }

    func checkpoint(_ state: CoachPersistedState, to url: URL, edit: SessionEdit?,
                    completed: @escaping @MainActor @Sendable (String?) -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { [self] in
            do {
                try write(state, to: url, edit: edit)
                Task { @MainActor in completed(nil) }
            } catch {
                let description = error.localizedDescription
                Task { @MainActor in completed(description) }
            }
        }
        queue.async(execute: work)
        return work
    }

    func flush() -> String? { queue.sync { lastError?.localizedDescription } }
}
