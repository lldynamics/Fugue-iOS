import Foundation

/// Incrementally separates a leading `<think>...</think>` (or `<thinking>...</thinking>`) block
/// from regular assistant content across arbitrary SSE token boundaries.
public struct ThinkTagStreamParser: Sendable {
    public enum Segment: Equatable, Sendable {
        case reasoning(String)
        case content(String)
    }

    private enum Phase: Sendable {
        case detecting
        case insideThink
        case afterThink
        case passthrough
    }

    private static let tagPairs: [(open: String, close: String)] = [
        ("<think>", "</think>"),
        ("<thinking>", "</thinking>")
    ]
    private static let maxLeadingWhitespaceUTF8Bytes = 256

    private var phase: Phase = .detecting
    private var buffer = ""
    private var activeCloseTag = "</think>"

    public init() {}

    public mutating func feed(_ chunk: String) -> [Segment] {
        guard !chunk.isEmpty else { return [] }
        switch phase {
        case .passthrough:
            return [.content(chunk)]
        case .afterThink:
            return consumeAfterThink(chunk)
        case .insideThink:
            return consumeInsideThink(chunk)
        case .detecting:
            return consumeDetecting(chunk)
        }
    }

    public mutating func finish() -> [Segment] {
        defer { buffer = "" }
        guard !buffer.isEmpty else { return [] }
        switch phase {
        case .insideThink:
            return [.reasoning(buffer)]
        case .detecting:
            return [.content(buffer)]
        case .afterThink, .passthrough:
            return []
        }
    }

    // MARK: - Phases

    private mutating func consumeDetecting(_ chunk: String) -> [Segment] {
        buffer.append(chunk)
        let leading = buffer.drop(while: \.isWhitespace)
        if leading.isEmpty {
            if buffer.utf8.count >= Self.maxLeadingWhitespaceUTF8Bytes {
                phase = .passthrough
                let output = buffer
                buffer = ""
                return [.content(output)]
            }
            return []
        }

        for pair in Self.tagPairs where leading.hasPrefix(pair.open) {
            var rest = String(leading.dropFirst(pair.open.count))
            if rest.hasPrefix("\r\n") || rest.hasPrefix("\n") || rest.hasPrefix("\r") {
                rest.removeFirst()
            }
            buffer = ""
            activeCloseTag = pair.close
            phase = .insideThink
            return rest.isEmpty ? [] : consumeInsideThink(rest)
        }

        if Self.tagPairs.contains(where: { $0.open.hasPrefix(leading) }) {
            return []
        }

        phase = .passthrough
        let output = buffer
        buffer = ""
        return [.content(output)]
    }

    private mutating func consumeInsideThink(_ chunk: String) -> [Segment] {
        buffer.append(chunk)

        if let closeRange = buffer.range(of: activeCloseTag) {
            var outputs: [Segment] = []
            let thought = String(buffer[..<closeRange.lowerBound])
            if !thought.isEmpty {
                outputs.append(.reasoning(thought))
            }
            let rest = String(buffer[closeRange.upperBound...])
            buffer = ""
            phase = .afterThink
            outputs.append(contentsOf: rest.isEmpty ? [] : consumeAfterThink(rest))
            return outputs
        }

        if let partialIndex = trailingPartialMatchIndex(in: buffer, target: activeCloseTag) {
            let safePart = String(buffer[..<partialIndex])
            buffer = String(buffer[partialIndex...])
            return safePart.isEmpty ? [] : [.reasoning(safePart)]
        }

        let all = buffer
        buffer = ""
        return [.reasoning(all)]
    }

    private mutating func consumeAfterThink(_ chunk: String) -> [Segment] {
        let trimmed = chunk.drop(while: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
        guard !trimmed.isEmpty else { return [] }
        phase = .passthrough
        return [.content(String(trimmed))]
    }

    private func trailingPartialMatchIndex(in text: String, target: String) -> String.Index? {
        let maxPrefixLen = min(text.count, target.count - 1)
        guard maxPrefixLen >= 1 else { return nil }
        for len in stride(from: maxPrefixLen, through: 1, by: -1) {
            let suffixStart = text.index(text.endIndex, offsetBy: -len)
            if target.hasPrefix(text[suffixStart...]) {
                return suffixStart
            }
        }
        return nil
    }
}
