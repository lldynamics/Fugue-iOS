import Foundation

/// Lightweight heuristic deciding whether recent user messages in a conversation prefer English prompts
/// (shared across chat turns, group discussions, friend memory extraction, and live voice).
@MainActor
enum PromptLanguageDetector {
    static func prefersEnglish(in messages: [ChatMessage]) -> Bool {
        let recentUserTexts = messages
            .filter { $0.role == .user && !$0.assistanceMetadata.isExcludedFromContext }
            .suffix(6)
            .map(\.content)
        guard !recentUserTexts.isEmpty else { return false }
        var cjkCount = 0
        var latinLetterCount = 0
        for text in recentUserTexts {
            for scalar in text.unicodeScalars {
                if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                    cjkCount += 1
                } else if (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) {
                    latinLetterCount += 1
                }
            }
        }
        return cjkCount == 0 && latinLetterCount >= 4
    }
}
