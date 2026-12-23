import Foundation
import FugueCore

/// Pull one complete event at a time. Unlike AsyncBytes.lines, preserve blank lines;
/// unlike a producer task, do not read ahead into an unbounded event queue.
public enum SSEDecoder {
    public static let defaultMaximumBytes = 2 * 1024 * 1024
    public static let maximumStreamBytes = 32 * 1024 * 1024
    public static let maximumEvents = 200_000

    public static func streamLimit(forEventLimit limit: Int) -> Int {
        // Image responses can repeat the complete image in both item and completion events.
        max(maximumStreamBytes, min(20 * 1024 * 1024, max(0, limit)) * 3)
    }

    public static func events<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        maximumBytes: Int = defaultMaximumBytes,
        onActivity: (@Sendable () -> Void)? = nil
    ) -> Events<Bytes> where Bytes.Element == UInt8 {
        Events(bytes: bytes, maximumBytes: maximumBytes, onActivity: onActivity)
    }

    public static func jsonObject(_ data: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else {
            throw LLMError.apiError(String(localized: "流式响应格式无效，回复可能不完整。"))
        }
        return object
    }

    public struct Events<Bytes: AsyncSequence>: AsyncSequence where Bytes.Element == UInt8 {
        public typealias Element = String
        let bytes: Bytes
        let maximumBytes: Int
        let onActivity: (@Sendable () -> Void)?

        public init(bytes: Bytes, maximumBytes: Int = defaultMaximumBytes, onActivity: (@Sendable () -> Void)? = nil) {
            self.bytes = bytes
            self.maximumBytes = maximumBytes
            self.onActivity = onActivity
        }

        public func makeAsyncIterator() -> Iterator {
            Iterator(bytes: bytes.makeAsyncIterator(), maximumBytes: maximumBytes, onActivity: onActivity)
        }

        public struct Iterator: AsyncIteratorProtocol {
            var bytes: Bytes.AsyncIterator
            let maximumBytes: Int
            let onActivity: (@Sendable () -> Void)?
            private var line = Data()
            private var fields: [String] = []
            private var eventSize = 0
            private var bytesSinceTouch = 0
            private let streamLimit: Int
            private var streamBytes = 0
            private var emittedEvents = 0
            private var skipLF = false
            private var firstLine = true
            private var ended = false

            init(bytes: Bytes.AsyncIterator, maximumBytes: Int = defaultMaximumBytes, onActivity: (@Sendable () -> Void)? = nil) {
                self.bytes = bytes
                self.maximumBytes = maximumBytes
                self.streamLimit = SSEDecoder.streamLimit(forEventLimit: maximumBytes)
                self.onActivity = onActivity
            }

            public mutating func next() async throws -> String? {
                guard !ended else { return nil }
                try Task.checkCancellation()
                while let byte = try await bytes.next() {
                    try Task.checkCancellation()
                    streamBytes += 1
                    guard streamBytes <= streamLimit else { throw LLMError.interruptedStream }
                    if skipLF { skipLF = false; if byte == 10 { continue } }
                    if byte == 13 || byte == 10 {
                        bytesSinceTouch = 0
                        onActivity?()
                        skipLF = byte == 13
                        if let event = try finishLine() {
                            emittedEvents += 1
                            guard emittedEvents <= SSEDecoder.maximumEvents else { throw LLMError.interruptedStream }
                            return event
                        }
                    } else {
                        line.append(byte)
                        guard line.count <= maximumBytes else { throw LLMError.interruptedStream }
                        bytesSinceTouch += 1
                        if bytesSinceTouch >= 256 {
                            bytesSinceTouch = 0
                            onActivity?()
                        }
                    }
                }
                ended = true
                if !fields.isEmpty {
                    let event = fields.joined(separator: "\n")
                    fields.removeAll(keepingCapacity: true)
                    eventSize = 0
                    emittedEvents += 1
                    guard emittedEvents <= SSEDecoder.maximumEvents else { throw LLMError.interruptedStream }
                    return event
                }
                if !line.isEmpty, let trailing = String(data: line, encoding: .utf8) {
                    let trimmed = trailing.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("data:") {
                        var payload = String(trimmed.dropFirst(5))
                        if payload.hasPrefix(" ") { payload.removeFirst() }
                        let cleanPayload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                        if cleanPayload == "[DONE]" || (
                            cleanPayload.hasPrefix("{") && cleanPayload.hasSuffix("}") &&
                            (try? JSONSerialization.jsonObject(with: Data(cleanPayload.utf8))) != nil
                        ) {
                            line.removeAll(keepingCapacity: true)
                            return payload
                        }
                    }
                }
                return nil
            }

            private mutating func finishLine() throws -> String? {
                defer { line.removeAll(keepingCapacity: true) }
                if firstLine {
                    firstLine = false
                    if line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
                }
                if line.isEmpty {
                    let event = fields.isEmpty ? nil : fields.joined(separator: "\n")
                    fields.removeAll(keepingCapacity: true)
                    eventSize = 0
                    return event
                }
                guard let text = String(data: line, encoding: .utf8) else { throw LLMError.interruptedStream }
                if text == "data" || text.hasPrefix("data:") {
                    var field = text == "data" ? "" : String(text.dropFirst(5))
                    if field.hasPrefix(" ") { field.removeFirst() }
                    eventSize += line.count + 1
                    guard eventSize <= maximumBytes else { throw LLMError.interruptedStream }
                    fields.append(field)
                }
                return nil
            }
        }
    }
}
