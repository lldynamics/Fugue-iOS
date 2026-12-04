import Foundation

/// Sentence-aligned text chunking and JSON request payload encoding for Cloud TTS APIs.
enum CloudSpeechTextChunker {
    static let maxInputCharacters = 4096

    /// Splits arbitrarily long cleaned text into sentence-aligned chunks so Cloud TTS starts playing
    /// quickly (short first chunk) and never truncates beyond the 4,096-character API ceiling.
    static func splitForStreaming(
        _ cleanedSpeechText: String,
        firstChunkMax: Int = 520,
        subsequentMax: Int = 3200
    ) -> [String] {
        var remaining = cleanedSpeechText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remaining.isEmpty else { return [] }
        let capFirst = min(maxInputCharacters, max(120, firstChunkMax))
        let capNext = min(maxInputCharacters, max(400, subsequentMax))
        if remaining.count <= capFirst { return [remaining] }

        var chunks: [String] = []
        let sentenceBoundary = CharacterSet(charactersIn: "。！？.!?\n")
        let clauseBoundary = CharacterSet(charactersIn: "，,;；:： ")
        while !remaining.isEmpty {
            let limit = chunks.isEmpty ? capFirst : capNext
            if remaining.count <= limit {
                chunks.append(remaining)
                break
            }
            let prefix = String(remaining.prefix(limit))
            let minAccept = max(60, limit / 3)
            var splitEnd: String.Index?
            if let range = prefix.rangeOfCharacter(from: sentenceBoundary, options: .backwards),
               prefix.distance(from: prefix.startIndex, to: range.upperBound) >= minAccept {
                splitEnd = range.upperBound
            } else if let range = prefix.rangeOfCharacter(from: clauseBoundary, options: .backwards),
                      prefix.distance(from: prefix.startIndex, to: range.upperBound) >= minAccept {
                splitEnd = range.upperBound
            }
            let cutCount = splitEnd.map { prefix.distance(from: prefix.startIndex, to: $0) } ?? limit
            let cutIndex = remaining.index(remaining.startIndex, offsetBy: cutCount)
            let piece = String(remaining[..<cutIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { chunks.append(piece) }
            remaining = String(remaining[cutIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return chunks
    }

    static func prepareInputText(_ cleanedSpeechText: String, maxCharacters: Int = maxInputCharacters) -> String {
        let trimmed = cleanedSpeechText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        let prefix = String(trimmed.prefix(maxCharacters))
        let boundarySet = CharacterSet(charactersIn: "。！？.!?\n")
        if let lastRange = prefix.rangeOfCharacter(from: boundarySet, options: .backwards) {
            let candidate = String(prefix[..<lastRange.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= maxCharacters / 2 {
                return candidate
            }
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func buildRequestBody(model: String, voice: String, input: String) throws -> Data {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: [String: Any] = [
            "model": cleanModel.isEmpty ? "tts-1" : cleanModel,
            "input": input,
            "voice": cleanVoice.isEmpty ? "alloy" : cleanVoice,
            "response_format": "mp3"
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }
}
