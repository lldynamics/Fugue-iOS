import CryptoKit
import Foundation
import FugueCore

public extension UUID {
    init(contentOf data: Data) {
        self.init(manuscriptDigest: SHA256.hash(data: data))
    }

    fileprivate init(manuscriptDigest: SHA256.Digest) {
        let b = Array(manuscriptDigest.prefix(16))
        self.init(uuid: (
            b[0], b[1], b[2], b[3], b[4], b[5], (b[6] & 15) | 128, b[7],
            (b[8] & 63) | 128, b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        ))
    }
}

public struct BookChapter: Codable, Equatable, Sendable {
    public var title: String
    public var text: String

    public init(title: String, text: String) {
        self.title = title
        self.text = text
    }
}

public struct BookChapterMeta: Codable, Equatable, Sendable {
    public var index: Int
    public var title: String
    public var byteSize: Int
    public var utf16Length: Int
    public var blobDigest: String
    public var previewSnippet: String

    public init(
        index: Int,
        title: String,
        byteSize: Int,
        utf16Length: Int,
        blobDigest: String,
        previewSnippet: String
    ) {
        self.index = index
        self.title = title
        self.byteSize = byteSize
        self.utf16Length = utf16Length
        self.blobDigest = blobDigest
        self.previewSnippet = previewSnippet
    }
}

public enum BookManuscriptValidationError: Error, Sendable {
    case invalidBook
    case textLimit
}

public struct BookManuscript: Sendable {
    public static let maximumTextBytes = 12 * 1_024 * 1_024
    public static let maximumChapters = 5_000
    public let title: String
    public let chapters: [BookChapter]

    public init(title: String, chapters: [BookChapter]) {
        self.title = title
        self.chapters = chapters
    }

    public func encoded() throws -> Data {
        guard !title.isEmpty, title.count <= 300, !chapters.isEmpty, chapters.count <= Self.maximumChapters else {
            throw BookManuscriptValidationError.invalidBook
        }
        var bytes = 0
        for chapter in chapters {
            guard !chapter.text.isEmpty, !chapter.title.isEmpty, chapter.title.count <= 300 else {
                throw BookManuscriptValidationError.invalidBook
            }
            bytes += chapter.text.utf8.count + chapter.title.utf8.count
            guard bytes <= Self.maximumTextBytes else {
                throw BookManuscriptValidationError.textLimit
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(chapters)
    }

    public static func identifier(for data: Data) -> UUID {
        UUID(contentOf: data)
    }
}

public enum BookChapterCASHelper {
    public static func shardChapters(_ chapters: [BookChapter], into store: CASBlobStore) throws -> [BookChapterMeta] {
        var result: [BookChapterMeta] = []
        result.reserveCapacity(chapters.count)
        for (index, chapter) in chapters.enumerated() {
            let data = Data(chapter.text.utf8)
            let digest = try store.storeData(data)
            let snippet = String(chapter.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
            result.append(BookChapterMeta(
                index: index,
                title: chapter.title,
                byteSize: data.count,
                utf16Length: chapter.text.utf16.count,
                blobDigest: digest,
                previewSnippet: snippet
            ))
        }
        return result
    }

    public static func encodeManifest(_ metas: [BookChapterMeta]) -> Data {
        guard !metas.isEmpty else { return Data() }
        return (try? JSONEncoder().encode(metas)) ?? Data()
    }

    public static func decodeManifest(_ data: Data) -> [BookChapterMeta] {
        guard !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([BookChapterMeta].self, from: data)) ?? []
    }

    public static func loadChapter(at index: Int, manifest: [BookChapterMeta], from store: CASBlobStore) -> BookChapter? {
        guard manifest.indices.contains(index) else { return nil }
        let meta = manifest[index]
        guard let text = store.loadText(forDigest: meta.blobDigest) else { return nil }
        return BookChapter(title: meta.title, text: text)
    }

    public static func loadChapters(manifest: [BookChapterMeta], from store: CASBlobStore) -> [BookChapter] {
        manifest.compactMap { meta in
            guard let text = store.loadText(forDigest: meta.blobDigest) else { return nil }
            return BookChapter(title: meta.title, text: text)
        }
    }

    /// Hash the same compact JSON array used for book IDs while keeping one chapter in memory.
    public static func manuscriptIdentifier(manifest: [BookChapterMeta], from store: CASBlobStore) throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var hash = SHA256()
        hash.update(data: Data([0x5b])) // [
        for (index, meta) in manifest.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                guard meta.index == index, meta.byteSize >= 0,
                      let bytes = store.loadData(forDigest: meta.blobDigest, maximumBytes: meta.byteSize),
                      bytes.count == meta.byteSize, CASBlobStore.sha256Hex(of: bytes) == meta.blobDigest.lowercased(),
                      let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                if index > 0 { hash.update(data: Data([0x2c])) }
                hash.update(data: try encoder.encode(BookChapter(title: meta.title, text: text)))
            }
        }
        hash.update(data: Data([0x5d])) // ]
        return UUID(manuscriptDigest: hash.finalize())
    }

    public static func encodeCanonicalManuscript(_ chapters: [BookChapter]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(chapters)
    }

    public static func sliceUTF16Text(chapterText: String, utf16Offset: Int, utf16Length: Int) -> String {
        guard !chapterText.isEmpty, utf16Length > 0 else { return "" }
        let utf16 = chapterText.utf16
        let safeStartOffset = max(0, min(utf16Offset, utf16.count))
        let safeEndOffset = max(safeStartOffset, min(utf16.count, safeStartOffset + utf16Length))
        let startIdx = utf16.index(utf16.startIndex, offsetBy: safeStartOffset)
        let endIdx = utf16.index(utf16.startIndex, offsetBy: safeEndOffset)
        return String(utf16[startIdx..<endIdx]) ?? ""
    }
}
