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
        var remaining = cleanedSpeechText.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        let capFirst = min(maxInputCharacters, max(120, firstChunkMax))
        let capNext = min(maxInputCharacters, max(400, subsequentMax))

        var chunks: [String] = []
        let sentenceBoundary = CharacterSet(charactersIn: "。！？.!?\n")
        let clauseBoundary = CharacterSet(charactersIn: "，,;；:： ")
        while !remaining.isEmpty {
            let limit = chunks.isEmpty ? capFirst : capNext
            let window = remaining.prefix(limit)
            if window.endIndex == remaining.endIndex {
                chunks.append(String(remaining))
                break
            }

            // Work only inside the next request window. Keep indices on grapheme boundaries.
            let earliest = window.index(window.startIndex, offsetBy: max(60, limit / 3) - 1)
            let candidates = window[earliest...]
            func cutAfterBoundary(in set: CharacterSet) -> String.Index? {
                guard let stop = candidates.lastIndex(where: { $0.unicodeScalars.contains(where: set.contains) }) else { return nil }
                // A combining mark after punctuation keeps the whole grapheme in the next chunk.
                let endsAtBoundary = candidates[stop].unicodeScalars.last.map(set.contains) == true
                let cut = endsAtBoundary ? candidates.index(after: stop) : stop
                return cut > earliest ? cut : nil
            }
            let cut = cutAfterBoundary(in: sentenceBoundary) ?? cutAfterBoundary(in: clauseBoundary) ?? window.endIndex
            let piece = remaining[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { chunks.append(piece) }
            let tail = remaining[cut...].unicodeScalars.drop(while: CharacterSet.whitespacesAndNewlines.contains)
            remaining = remaining[tail.startIndex...]
        }
        return chunks
    }

    static func prepareInputText(_ cleanedSpeechText: String, maxCharacters: Int = maxInputCharacters) -> String {
        guard maxCharacters > 0 else { return "" }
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
