import Darwin
import Foundation
import SwiftData
import FuguePersistence

/// An unfinished scan belongs to the database that imported it. Text in the shelf remains
/// authoritative; these local files only supply input and a cursor for offline recognition.
struct PDFOCRJobStore: Equatable, Sendable {
    struct Record: Codable, Sendable {
        var remaining: [Int]
        let total: Int
        var recognized = 0
        var omitted: [Int] = []
        var noReadableText = false

        func validate() throws {
            guard (1...BookManuscript.maximumChapters).contains(total),
                  recognized >= 0, recognized <= total - remaining.count - omitted.count,
                  remaining == Array(Set(remaining)).sorted(),
                  remaining.allSatisfy({ (0..<total).contains($0) }),
                  omitted == Array(Set(omitted)).sorted(),
                  omitted.allSatisfy({ (1...total).contains($0) }),
                  Set(remaining.map { $0 + 1 }).isDisjoint(with: omitted),
                  !noReadableText || (remaining.isEmpty && omitted.isEmpty) else { throw BookImportError.invalidBook }
        }
    }

    let directory: URL

    init?(container: ModelContainer) {
        guard let config = container.configurations.first(where: { !$0.isStoredInMemoryOnly }) else { return nil }
        directory = config.url.appendingPathExtension("ocr-jobs")
    }

    private func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    func source(_ id: UUID) -> URL { folder(id).appendingPathComponent("source.pdf") }
    private func checkpoint(_ id: UUID) -> URL { folder(id).appendingPathComponent("progress.json") }

    /// Do the potentially large write off the main actor. Publish it on the same volume by rename.
    func stagePDF(_ bytes: Data) throws -> URL {
        let fm = FileManager.default
        var root = directory
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.complete])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try root.setResourceValues(attributes)
        let tmp = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true)
        let file = tmp.appendingPathComponent("source.pdf")
        do {
            try bytes.write(to: file, options: [.completeFileProtection])
            return file
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    func install(_ staged: URL, for id: UUID, initial: Record) throws {
        try initial.validate()
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder(id).path) {
            // A new book must never expose half of a job, even if the process stops
            // between publishing the original PDF and publishing its first checkpoint.
            let package = staged.deletingLastPathComponent()
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: package.path)
            try JSONEncoder().encode(initial).write(to: package.appendingPathComponent("progress.json"),
                                                    options: [.atomic, .completeFileProtection])
            guard rename(package.path, folder(id).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        // Reimporting the same content ID can replace a damaged input. Its previous
        // checkpoint is still valid until the replacement checkpoint commits.
        guard rename(staged.path, source(id).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try save(initial, for: id)
    }

    func ids() throws -> [UUID] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles]).compactMap { UUID(uuidString: $0.lastPathComponent) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    func load(_ id: UUID) throws -> Record {
        let bytes = try Data(contentsOf: checkpoint(id))
        let record = try JSONDecoder().decode(Record.self, from: bytes)
        try record.validate()
        return record
    }

    func save(_ record: Record, for id: UUID) throws {
        try record.validate()
        try JSONEncoder().encode(record).write(to: checkpoint(id), options: [.atomic, .completeFileProtection])
    }

    func remove(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: folder(id)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
    }
}
