import Foundation
import FugueCore
import Synchronization
import ZIPFoundation

public enum OOXMLPackageLimits {
    public static let maxExpandedBytes = 64 * 1_024 * 1_024
    public static let maxEntryCount = 40_000
    public static let xmlEntryLimit = 16 * 1_024 * 1_024
    public static let maxXMLDepth = 128
    public static let maxSheets = 200
    public static let maxRowsPerSheet = 5_000
    public static let maxColsPerRow = 64
    public static let maxSharedStrings = 250_000
    public static let maxSharedStringCacheEntries = 10_000
    public static let maxWordElements = 100_000
    public static let maxReferencePathBytes = 8_192
    public static let maxReferencePathSegments = 256
}

/// Bounded ZIP package reader for Office Open XML containers (.docx, .xlsx, .pptx).
/// Guards against entry bombs, duplicate paths, encrypted Office packages, decompression bombs,
/// CRC corruption, and zip-slip / external-scheme relationship paths.
public final class OOXMLPackageReader {
    private let archive: Archive
    private let entries: [String: Entry]
    private var expandedBytes = 0

    public var entryPaths: [String] {
        Array(entries.keys)
    }

    public init(data: Data) throws {
        try Task.checkCancellation()
        guard !data.isEmpty else { throw BookImportError.invalidBook }
        let archive: Archive
        let expectedEntries: Int
        do {
            expectedEntries = try ZIPArchivePreflight.validate(data)
            archive = try Archive(data: data, accessMode: .read)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BookImportError.invalidBook
        }

        var map: [String: Entry] = [:]
        var totalEntriesSeen = 0
        for entry in archive {
            try Task.checkCancellation()
            totalEntriesSeen += 1
            guard totalEntriesSeen <= OOXMLPackageLimits.maxEntryCount else {
                throw BookImportError.invalidBook
            }
            guard entry.type == .file else { continue }
            guard map.updateValue(entry, forKey: entry.path) == nil else {
                throw BookImportError.invalidBook
            }
        }
        guard totalEntriesSeen == expectedEntries else { throw BookImportError.invalidBook }

        if map["EncryptedPackage"] != nil {
            throw BookImportError.locked
        }

        self.archive = archive
        self.entries = map
    }

    public func contains(_ path: String) -> Bool {
        entries[path] != nil
    }

    public func readOptional(_ path: String, limit: Int = OOXMLPackageLimits.xmlEntryLimit) throws -> Data? {
        guard let entry = entries[path] else { return nil }
        guard entry.uncompressedSize <= UInt64(limit),
              entry.uncompressedSize <= UInt64(max(0, OOXMLPackageLimits.maxExpandedBytes - expandedBytes)) else {
            throw BookImportError.textLimit
        }
        var result = Data()
        let crc = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= limit - result.count,
                  chunk.count <= OOXMLPackageLimits.maxExpandedBytes - expandedBytes else {
                throw BookImportError.textLimit
            }
            result.append(chunk)
            expandedBytes += chunk.count
        }
        guard UInt64(result.count) == entry.uncompressedSize, crc == entry.checksum else {
            throw BookImportError.invalidBook
        }
        return result
    }

    public func readRequired(_ path: String, limit: Int = OOXMLPackageLimits.xmlEntryLimit) throws -> Data {
        guard let bytes = try readOptional(path, limit: limit) else {
            throw BookImportError.invalidBook
        }
        return bytes
    }

    public static func resolvePackagePath(_ target: String, relativeTo basePart: String, allowAbsolute: Bool = true) -> String? {
        guard target.utf8.count <= OOXMLPackageLimits.maxReferencePathBytes,
              basePart.utf8.count <= OOXMLPackageLimits.maxReferencePathBytes,
              basePart.utf8.lazy.filter({ $0 == 47 }).count <= OOXMLPackageLimits.maxReferencePathSegments,
              !basePart.contains("\\") else { return nil }
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"),
              let parts = URLComponents(string: trimmed),
              parts.scheme == nil, parts.host == nil,
              let decoded = parts.percentEncodedPath.removingPercentEncoding,
              !decoded.isEmpty, !decoded.contains("\\"),
              decoded.utf8.count <= OOXMLPackageLimits.maxReferencePathBytes,
              decoded.utf8.lazy.filter({ $0 == 47 }).count <= OOXMLPackageLimits.maxReferencePathSegments,
              allowAbsolute || !decoded.hasPrefix("/") else { return nil }

        var components: [String]
        if decoded.hasPrefix("/") {
            components = []
        } else {
            components = basePart.split(separator: "/").dropLast().map(String.init)
        }
        for segment in decoded.drop(while: { $0 == "/" }).split(separator: "/") {
            if segment == "." || segment.isEmpty { continue }
            if segment == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
            } else {
                components.append(String(segment))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    private static let trailingRegexCache = Mutex<[String: NSRegularExpression]>([:])

    public static func trailingNumber(matching pattern: String, in text: String) -> Int? {
        let regex: NSRegularExpression? = trailingRegexCache.withLock { cache in
            if let existing = cache[pattern] { return existing }
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
            cache[pattern] = compiled
            return compiled
        }
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let groupRange = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[groupRange])
    }
}
