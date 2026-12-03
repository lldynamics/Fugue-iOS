import Foundation

enum CoachHistoryWriter {
    static func readHistory(from url: URL) throws -> CoachPersistedState {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CoachPersistedState.self, from: data)
    }

    static func writeHistory(_ state: CoachPersistedState, to url: URL) throws {
        try state.writeHistory(to: url)
    }
}

extension CoachPersistedState {
    private struct Metadata: Encodable {
        let state: CoachPersistedState

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CoachPersistedState.CodingKeys.self)
            try state.encodeMetadata(into: &container)
        }
    }

    /// Writes the same JSON object used by older installations. Encode one history record
    /// at a time so an import need not allocate another encoded copy of the merged history.
    func writeHistory(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var header = try encoder.encode(Metadata(state: self))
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
        func appendArray<T: Encodable>(_ records: [T], key: CodingKeys) throws {
            buffer.append(contentsOf: ",\"\(key.rawValue)\":[".utf8)
            for (index, record) in records.enumerated() {
                if index > 0 { buffer.append(UInt8(ascii: ",")) }
                buffer.append(try encoder.encode(record))
                if buffer.count >= 64 * 1024 {
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: false)
                }
            }
            buffer.append(UInt8(ascii: "]"))
        }
        try appendArray(pausedLessons, key: .pausedLessons)
        try appendArray(journalEntries, key: .journalEntries)
        try appendArray(reviewCards, key: .reviewCards)
        try appendArray(freePracticeSessions, key: .freePracticeSessions)
        buffer.append(UInt8(ascii: "}"))
        try file.write(contentsOf: buffer)
        try file.close()
        guard rename(staging.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
