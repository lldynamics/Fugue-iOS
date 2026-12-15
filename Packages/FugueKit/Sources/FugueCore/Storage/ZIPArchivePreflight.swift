import Foundation

/// Validate the metadata ZIPFoundation will traverse before opening an archive.
/// The same checks apply to in-memory documents and the protected backup copy.
public enum ZIPArchivePreflight {
    private static let maximumTailBytes = 65_535 + 22
    private static let maximumEntries = 50_000
    public enum InvalidArchive: Error, Sendable { case invalid }

    private struct Source {
        let size: Int
        let read: (Int, Int) throws -> Data

        func bytes(_ offset: Int, _ count: Int) throws -> [UInt8] {
            guard offset >= 0, count >= 0, offset <= size, count <= size - offset else { throw InvalidArchive.invalid }
            let result = try read(offset, count)
            guard result.count == count else { throw InvalidArchive.invalid }
            return Array(result)
        }
    }

    @discardableResult
    public static func validate(_ data: Data) throws -> Int {
        try validate(Source(size: data.count) { offset, count in
            data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
        })
    }

    @discardableResult
    public static func validate(fileURL: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard let count = Int(exactly: size) else { throw InvalidArchive.invalid }
        return try validate(Source(size: count) { offset, length in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: length) ?? Data()
        })
    }

    private static func number(_ bytes: [UInt8], _ offset: Int, _ length: Int) throws -> UInt64 {
        guard offset >= 0, length > 0, length <= 8, offset <= bytes.count, length <= bytes.count - offset else {
            throw InvalidArchive.invalid
        }
        var value: UInt64 = 0
        for i in 0..<length { value |= UInt64(bytes[offset + i]) << (i * 8) }
        return value
    }

    private static func integer(_ value: UInt64) throws -> Int {
        guard let result = Int(exactly: value) else { throw InvalidArchive.invalid }
        return result
    }

    private static func end(_ offset: Int, _ length: Int, within limit: Int) throws -> Int {
        guard offset >= 0, length >= 0, offset <= limit, length <= limit - offset else { throw InvalidArchive.invalid }
        return offset + length
    }

    private struct ZIP64Values {
        var uncompressed: UInt64?
        var compressed: UInt64?
        var localOffset: UInt64?
        var disk: UInt64?
        var recognized = false
    }

    private struct LocalRecord {
        let flags: UInt64
        let method: UInt64
        let checksum: UInt64
        let compressed: UInt64
        let uncompressed: UInt64
        let nameOffset: Int
        let nameLength: Int
        let dataStart: Int
    }

    private static func zip64Values(_ extra: [UInt8], uncompressed: Bool, compressed: Bool,
                                    localOffset: Bool, disk: Bool) throws -> ZIP64Values {
        let needed = (uncompressed ? 8 : 0) + (compressed ? 8 : 0) + (localOffset ? 8 : 0) + (disk ? 4 : 0)
        var result = ZIP64Values()
        var position = 0
        var found = false
        while position < extra.count {
            guard extra.count - position >= 4 else { throw InvalidArchive.invalid }
            let id = try number(extra, position, 2)
            let length = try integer(number(extra, position + 2, 2))
            let next = try end(position + 4, length, within: extra.count)
            if id == 1 {
                guard !found else { throw InvalidArchive.invalid }
                found = true
                if needed > 0 {
                    // ZIPFoundation accepts only the fields corresponding to sentinel values.
                    guard length == needed else { throw InvalidArchive.invalid }
                    var cursor = position + 4
                    if uncompressed { result.uncompressed = try number(extra, cursor, 8); cursor += 8 }
                    if compressed { result.compressed = try number(extra, cursor, 8); cursor += 8 }
                    if localOffset { result.localOffset = try number(extra, cursor, 8); cursor += 8 }
                    if disk { result.disk = try number(extra, cursor, 4) }
                    result.recognized = true
                } else if length == 0 && position < extra.count - 4 {
                    // Mirrors ZIPFoundation's extra-field scanner for an empty ZIP64 field.
                    result.recognized = true
                }
            }
            position = next
        }
        if needed > 0 && !result.recognized { throw InvalidArchive.invalid }
        return result
    }

    private static func validate(_ source: Source) throws -> Int {
        guard source.size >= 22 else { throw InvalidArchive.invalid }
        let tailSize = min(source.size, maximumTailBytes)
        let tail = try source.bytes(source.size - tailSize, tailSize)
        var eocdInTail: Int?
        for offset in stride(from: tail.count - 22, through: 0, by: -1) {
            if offset % 1_024 == 0 { try Task.checkCancellation() }
            if try number(tail, offset, 4) == 0x06054b50 {
                // Keep the same end-record selection as the patched ZIPFoundation reader.
                let comment = try integer(number(tail, offset + 20, 2))
                guard offset + 22 + comment == tail.count else { continue }
                eocdInTail = offset
                break
            }
        }
        guard let endOffset = eocdInTail else { throw InvalidArchive.invalid }
        let eocdOffset = source.size - tailSize + endOffset
        let eocd = Array(tail[endOffset..<(endOffset + 22)])
        guard try number(eocd, 4, 2) == 0, try number(eocd, 6, 2) == 0 else { throw InvalidArchive.invalid }
        let diskEntries = try number(eocd, 8, 2)
        var count64 = try number(eocd, 10, 2)
        var directorySize64 = try number(eocd, 12, 4)
        var directoryOffset64 = try number(eocd, 16, 4)
        var directoryLimit = eocdOffset
        var foundZIP64 = false
        if eocdOffset > 76 {
            let locator = try source.bytes(eocdOffset - 20, 20)
            let record = try source.bytes(eocdOffset - 76, 56)
            if try number(locator, 0, 4) == 0x07064b50, try number(record, 0, 4) == 0x06064b50,
               try number(record, 14, 2) >= 45 {
                foundZIP64 = true
                directoryLimit = eocdOffset - 76
                guard try number(locator, 4, 4) == 0, try number(locator, 16, 4) == 1,
                      try number(locator, 8, 8) == UInt64(directoryLimit),
                      try number(record, 4, 8) == 44, try number(record, 16, 4) == 0,
                      try number(record, 20, 4) == 0, try number(record, 24, 8) == number(record, 32, 8) else {
                    throw InvalidArchive.invalid
                }
                count64 = try number(record, 32, 8)
                directorySize64 = try number(record, 40, 8)
                directoryOffset64 = try number(record, 48, 8)
            }
        }
        if !foundZIP64 {
            guard diskEntries == count64, count64 != UInt64(UInt16.max),
                  directorySize64 != UInt64(UInt32.max), directoryOffset64 != UInt64(UInt32.max) else {
                throw InvalidArchive.invalid
            }
        }
        let count = try integer(count64)
        guard count <= maximumEntries else { throw InvalidArchive.invalid }
        let directoryOffset = try integer(directoryOffset64)
        let directoryEnd = try end(directoryOffset, integer(directorySize64), within: directoryLimit)
        var cursor = directoryOffset
        var localRecords: [Int: LocalRecord] = [:]
        for _ in 0..<count {
            try Task.checkCancellation()
            _ = try end(cursor, 46, within: directoryEnd)
            let central = try source.bytes(cursor, 46)
            guard try number(central, 0, 4) == 0x02014b50 else { throw InvalidArchive.invalid }
            let version = try number(central, 6, 2)
            let flags = try number(central, 8, 2)
            let method = try number(central, 10, 2)
            let crc = try number(central, 16, 4)
            let compressed32 = try number(central, 20, 4)
            let uncompressed32 = try number(central, 24, 4)
            let nameLength = try integer(number(central, 28, 2))
            let extraLength = try integer(number(central, 30, 2))
            let commentLength = try integer(number(central, 32, 2))
            let disk32 = try number(central, 34, 2)
            let local32 = try number(central, 42, 4)
            let variableLength = nameLength + extraLength + commentLength
            let next = try end(cursor + 46, variableLength, within: directoryEnd)
            let variable = try source.bytes(cursor + 46, variableLength)
            let name = Array(variable[0..<nameLength])
            let extra = Array(variable[nameLength..<(nameLength + extraLength)])
            let zip64 = try zip64Values(extra, uncompressed: uncompressed32 == UInt64(UInt32.max),
                                        compressed: compressed32 == UInt64(UInt32.max),
                                        localOffset: local32 == UInt64(UInt32.max), disk: disk32 == UInt64(UInt16.max))
            let compressed = zip64.compressed ?? compressed32
            let uncompressed = zip64.uncompressed ?? uncompressed32
            let localOffset = try integer(zip64.localOffset ?? local32)
            guard (zip64.disk ?? disk32) == 0, flags & 1 == 0,
                  compressed <= UInt64(Int64.max), uncompressed <= UInt64(Int64.max) else {
                throw InvalidArchive.invalid
            }
            if method == 0 && compressed != uncompressed { throw InvalidArchive.invalid }
            let local: LocalRecord
            if let cached = localRecords[localOffset] {
                local = cached
            } else {
                _ = try end(localOffset, 30, within: directoryOffset)
                let header = try source.bytes(localOffset, 30)
                guard try number(header, 0, 4) == 0x04034b50 else { throw InvalidArchive.invalid }
                let nameLength = try integer(number(header, 26, 2))
                let extraLength = try integer(number(header, 28, 2))
                let dataStart = try end(localOffset + 30, nameLength + extraLength, within: directoryOffset)
                let extra = try source.bytes(localOffset + 30 + nameLength, extraLength)
                let rawUncompressed = try number(header, 22, 4)
                let rawCompressed = try number(header, 18, 4)
                let extended = try zip64Values(extra, uncompressed: rawUncompressed == UInt64(UInt32.max),
                                               compressed: rawCompressed == UInt64(UInt32.max), localOffset: false, disk: false)
                local = try LocalRecord(flags: number(header, 6, 2), method: number(header, 8, 2),
                                        checksum: number(header, 14, 4), compressed: extended.compressed ?? rawCompressed,
                                        uncompressed: extended.uncompressed ?? rawUncompressed, nameOffset: localOffset + 30,
                                        nameLength: nameLength, dataStart: dataStart)
                localRecords[localOffset] = local
            }
            guard local.flags == flags, local.method == method, local.nameLength == nameLength,
                  try source.bytes(local.nameOffset, local.nameLength) == name else { throw InvalidArchive.invalid }
            let dataEnd = try end(local.dataStart, integer(method == 0 ? uncompressed : compressed), within: directoryOffset)
            if flags & 8 == 0 {
                guard local.checksum == crc, local.compressed == compressed,
                      local.uncompressed == uncompressed else { throw InvalidArchive.invalid }
            } else {
                let wide = (version & 0xff) >= 45 || zip64.recognized
                let descriptor = try source.bytes(dataEnd, wide ? 24 : 16)
                let hasSignature = try number(descriptor, 0, 4) == 0x08074b50
                let start = hasSignature ? 4 : 0
                _ = try end(dataEnd, (wide ? 20 : 12) + start, within: directoryOffset)
                let sizeLength = wide ? 8 : 4
                guard try number(descriptor, start, 4) == crc,
                      try number(descriptor, start + 4, sizeLength) == compressed,
                      try number(descriptor, start + 4 + sizeLength, sizeLength) == uncompressed else {
                    throw InvalidArchive.invalid
                }
            }
            cursor = next
        }
        guard cursor == directoryEnd else { throw InvalidArchive.invalid }
        return count
    }
}
