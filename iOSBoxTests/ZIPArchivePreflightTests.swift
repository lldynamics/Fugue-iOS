import Foundation
import FugueCore
import Testing
import ZIPFoundation
@testable import iOSBox
import FuguePersistence

@Suite("Bounded ZIP preflight")
struct ZIPArchivePreflightTests {
    private func archive() throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for (path, text, method) in [("plain.txt", "hello", CompressionMethod.none),
                                     ("目录/正文.txt", "compressed text", CompressionMethod.deflate)] {
            let bytes = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: method) { offset, size in
                let start = Int(offset)
                return bytes.subdata(in: start..<min(start + size, bytes.count))
            }
        }
        return try #require(archive.data)
    }

    @Test("End record must be complete and within the maximum comment window")
    func boundedEndRecord() throws {
        var valid = Data(repeating: 0, count: 22)
        valid.replaceSubrange(0..<4, with: [0x50, 0x4b, 0x05, 0x06])
        try ZIPArchivePreflight.validate(valid)
        var withComment = valid
        withComment[20] = 3
        withComment.append(contentsOf: [1, 2, 3])
        try ZIPArchivePreflight.validate(withComment)
        var truncated = withComment
        truncated.removeLast()
        #expect(throws: (any Error).self) { try ZIPArchivePreflight.validate(truncated) }
        #expect(throws: (any Error).self) { try ZIPArchivePreflight.validate(Data(repeating: 0, count: 1_000_000)) }
        var tooFar = valid
        tooFar.append(Data(repeating: 0, count: 65_536))
        #expect(throws: (any Error).self) { try ZIPArchivePreflight.validate(tooFar) }
    }

    @Test("Stored and deflated entries validate for memory and staged file readers")
    func validArchiveAcrossReaders() throws {
        let data = try archive()
        #expect(try ZIPArchivePreflight.validate(data) == 2)
        let document = try OOXMLPackageReader(data: data)
        #expect(document.contains("plain.txt"))
        #expect(try document.readRequired("目录/正文.txt") == Data("compressed text".utf8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        #expect(try ZIPArchivePreflight.validate(fileURL: url) == 2)
        let backup = try ZIPFoundationContainerReader(openingAt: url)
        #expect(Set(backup.entryPaths()) == ["plain.txt", "目录/正文.txt"])
    }

    @Test("A valid small ZIP64 archive remains readable")
    func validZIP64() throws {
        let encoded = "UEsDBC0AAAAIAOqliV1achkY//////////8MABQAZG9jdW1lbnQudHh0AQAQABIAAAAAAAAAFAAAAAAAAAArS8zJTFGoyiwwM1EoTswtyEkFAFBLAQItAy0AAAAIAOqliV1achkY//////////8MABQAAAAAAAAAAACAAQAAAABkb2N1bWVudC50eHQBABAAEgAAAAAAAAAUAAAAAAAAAFBLBgYsAAAAAAAAAC0ALQAAAAAAAAAAAAEAAAAAAAAAAQAAAAAAAABOAAAAAAAAAFIAAAAAAAAAUEsGBwAAAACgAAAAAAAAAAEAAABQSwUGAAAAAAEAAQBOAAAAUgAAAAAA"
        let data = try #require(Data(base64Encoded: encoded))
        #expect(try ZIPArchivePreflight.validate(data) == 1)
        let document = try OOXMLPackageReader(data: data)
        #expect(try document.readRequired("document.txt") == Data("valid zip64 sample".utf8))
        let emptyZIP64 = "UEsDBC0AAAAAAGKmiV0AAAAA//////////8JABQAZW1wdHkudHh0AQAQAAAAAAAAAAAAAAAAAAAAAABQSwECLQMtAAAAAABipoldAAAAAP//////////CQAcAAAAAAAAAAAAgAH/////ZW1wdHkudHh0AQAYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFBLBgYsAAAAAAAAAC0ALQAAAAAAAAAAAAEAAAAAAAAAAQAAAAAAAABTAAAAAAAAADsAAAAAAAAAUEsGBwAAAACOAAAAAAAAAAEAAABQSwUGAAAAAAEAAQBTAAAAOwAAAAAA"
        let empty = try #require(Data(base64Encoded: emptyZIP64))
        #expect(try ZIPArchivePreflight.validate(empty) == 1)
        let emptyDocument = try OOXMLPackageReader(data: empty)
        #expect(try emptyDocument.readRequired("empty.txt").isEmpty)
    }

    @Test("A comment containing a signature does not hide the real end record")
    func commentContainingSignature() throws {
        var data = try archive()
        let end = data.count - 22
        data[end + 20] = 40
        var comment = Data(repeating: 0, count: 40)
        comment.replaceSubrange(5..<9, with: [0x50, 0x4b, 0x05, 0x06])
        data.append(comment)
        #expect(try ZIPArchivePreflight.validate(data) == 2)
        #expect(try OOXMLPackageReader(data: data).readRequired("plain.txt") == Data("hello".utf8))
    }

    @Test("Signed, unsigned and ZIP64 data descriptors remain readable")
    func validDescriptors() throws {
        let fixtures = [
            "UEsDBBQACAAIAPGliV0AAAAAAAAAAAAAAAAIAAAAZmlsZS50eHRLSS1OLsosKMkvUihOzC3ISQUAUEsHCOkVj+ETAAAAEQAAAFBLAQIUAxQACAAIAPGliV3pFY/hEwAAABEAAAAIAAAAAAAAAAAAAACAAQAAAABmaWxlLnR4dFBLBQYAAAAAAQABADYAAABJAAAAAAA=",
            "UEsDBBQACAAIAPGliV0AAAAAAAAAAAAAAAAIAAAAZmlsZS50eHRLSS1OLsosKMkvUihOzC3ISQUA6RWP4RMAAAARAAAAUEsBAhQDFAAIAAgA8aWJXekVj+ETAAAAEQAAAAgAAAAAAAAAAAAAAIABAAAAAGZpbGUudHh0UEsFBgAAAAABAAEANgAAAEUAAAAAAA==",
            "UEsDBC0ACAAIAPGliV0AAAAA//////////8IABQAZmlsZS50eHQBABAAAAAAAAAAAAAAAAAAAAAAAEtJLU4uyiwoyS9SKE7MLchJBQBQSwcI6RWP4RMAAAAAAAAAEQAAAAAAAABQSwECLQMtAAgACADxpYld6RWP4f//////////CAAUAAAAAAAAAAAAgAEAAAAAZmlsZS50eHQBABAAEQAAAAAAAAATAAAAAAAAAFBLBgYsAAAAAAAAAC0ALQAAAAAAAAAAAAEAAAAAAAAAAQAAAAAAAABKAAAAAAAAAGUAAAAAAAAAUEsGBwAAAACvAAAAAAAAAAEAAABQSwUGAAAAAAEAAQBKAAAAZQAAAAAA"
        ]
        for encoded in fixtures {
            let data = try #require(Data(base64Encoded: encoded))
            #expect(try ZIPArchivePreflight.validate(data) == 1)
            let document = try OOXMLPackageReader(data: data)
            #expect(try document.readRequired("file.txt") == Data("descriptor sample".utf8))
        }
    }

    @Test("Directory count and local header offsets must stay within the archive")
    func malformedMetadataIsRejected() throws {
        let original = try archive()
        let eocd = original.count - 22
        var wrongCount = original
        wrongCount[eocd + 8] = 3
        wrongCount[eocd + 10] = 3
        #expect(throws: (any Error).self) { try ZIPArchivePreflight.validate(wrongCount) }
        let directoryOffset = Int(original[eocd + 16]) | (Int(original[eocd + 17]) << 8)
            | (Int(original[eocd + 18]) << 16) | (Int(original[eocd + 19]) << 24)
        var outside = original
        outside.replaceSubrange((directoryOffset + 42)..<(directoryOffset + 46), with: [0xfe, 0xff, 0xff, 0x7f])
        #expect(throws: (any Error).self) { try ZIPArchivePreflight.validate(outside) }
        #expect(throws: (any Error).self) { try OOXMLPackageReader(data: outside) }
    }

    @Test("Short or incomplete compressed input terminates with an error")
    func incompleteCompressedStream() throws {
        #expect(throws: (any Error).self) {
            _ = try Data.decompress(size: Int64(2), bufferSize: 64, skipCRC32: false,
                                    provider: { _, _ in Data([0]) }, consumer: { _ in })
        }
        #expect(throws: (any Error).self) {
            _ = try Data.decompress(size: Int64(1), bufferSize: 64, skipCRC32: false,
                                    provider: { _, size in size == 0 ? Data() : Data([0]) }, consumer: { _ in })
        }
    }
}
