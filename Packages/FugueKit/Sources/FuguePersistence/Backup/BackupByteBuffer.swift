import Darwin
import Foundation

/// Single-producer buffer for ZIP, Base64 and LZFSE output. Spill to an unlinked
/// file before crossing the heap limit, even when the final length is unknown.
public final class BackupByteBuffer {
    public static let memoryLimit = 4 * 1024 * 1024
    private let limit: Int
    private var memory = Data()
    private var file: FileHandle?
    private var count = 0
    private var finished = false

    init(limit: Int) {
        self.limit = limit
    }

    deinit { try? file?.close() }

    public static func collect(count: Int, produce: (_ append: (Data) throws -> Void) throws -> Void) throws -> Data {
        try Task.checkCancellation()
        guard count >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        let buffer = BackupByteBuffer(limit: count)
        if count > memoryLimit { try buffer.spill() }
        else { buffer.memory.reserveCapacity(count) }
        try produce(buffer.append)
        guard buffer.count == count else { throw CocoaError(.fileReadCorruptFile) }
        return try buffer.finish()
    }

    func append(_ chunk: Data) throws {
        try Task.checkCancellation()
        guard !finished, chunk.count <= limit - count else { throw CocoaError(.fileReadCorruptFile) }
        if file == nil, count + chunk.count > Self.memoryLimit { try spill() }
        if let file { try file.write(contentsOf: chunk) }
        else { memory.append(chunk) }
        count += chunk.count
    }

    private func spill() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtection])
        do {
            file = try FileHandle(forUpdating: url)
            try fm.removeItem(at: url)
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
        try file?.write(contentsOf: memory)
        memory = Data()
    }

    func finish() throws -> Data {
        try Task.checkCancellation()
        guard !finished else { throw CocoaError(.fileReadCorruptFile) }
        finished = true
        guard let file else { return memory }
        guard try file.offset() == UInt64(count) else { throw CocoaError(.fileReadCorruptFile) }
        guard let address = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE, file.fileDescriptor, 0),
              address != MAP_FAILED else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Data(bytesNoCopy: address, count: count, deallocator: .unmap)
    }
}
