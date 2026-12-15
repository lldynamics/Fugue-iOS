import Foundation
import FugueLLM

// MARK: - Word-Level Shadowing Alignment & Pronunciation Scoring

struct ShadowingEvaluationSummary: Equatable, Sendable {
    let score: Int
    let spokenTranscript: String
    let tokens: [ShadowingWordResult]

    var missedWords: [String] {
        tokens.filter { $0.state == .missed }.map(\.expectedWord)
    }

    var fuzzyWords: [String] {
        tokens.filter { $0.state == .fuzzy }.map(\.expectedWord)
    }
}

enum ShadowingEvaluator {
    struct SpokenWordToken: Sendable {
        let raw: String
        let normalized: String
        let confidence: Float
    }

    private nonisolated static let allowedTokenChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'"))
    private nonisolated static let apostropheChars = CharacterSet(charactersIn: "'")
    private nonisolated static let contractionMap: [String: String] = [
        "i'm": "iam", "i'll": "iwill", "we'll": "wewill", "you'll": "youwill",
        "don't": "donot", "doesn't": "doesnot", "didn't": "didnot", "can't": "cannot",
        "won't": "willnot", "it's": "itis", "that's": "thatis", "we're": "weare",
        "they're": "theyare", "you're": "youare", "i've": "ihave", "we've": "wehave"
    ]

    nonisolated static func cleanToken(_ word: String) -> String {
        let normalized = word.replacingOccurrences(of: "’", with: "'").lowercased()
        let scalars = normalized.unicodeScalars.filter { allowedTokenChars.contains($0) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: apostropheChars)
    }

    nonisolated static func evaluate(
        expectedSentence: String,
        spokenTranscript: String,
        segmentConfidences: [(word: String, confidence: Float)] = []
    ) -> ShadowingEvaluationSummary {
        let expected: [(display: String, norm: String)] = expectedSentence
            .components(separatedBy: .whitespacesAndNewlines)
            .compactMap {
                let norm = cleanToken($0)
                return norm.isEmpty ? nil : ($0, norm)
            }
        guard !expected.isEmpty else {
            return ShadowingEvaluationSummary(score: 0, spokenTranscript: spokenTranscript, tokens: [])
        }

        let spokenTokens = makeSpokenTokens(segmentConfidences: segmentConfidences, spokenTranscript: spokenTranscript)
        if spokenTokens.isEmpty {
            let missedAll = expected.map { ShadowingWordResult(expectedWord: $0.display, state: .missed, heardWord: nil) }
            return ShadowingEvaluationSummary(score: 0, spokenTranscript: spokenTranscript, tokens: missedAll)
        }

        let expectedCanon = expected.map { canonicalContraction($0.norm) }
        let spokenCanon = spokenTokens.map { canonicalContraction($0.normalized) }
        let n = expected.count
        let m = spokenTokens.count

        // Dynamic programming alignment between expected[0..<n] and spokenTokens[0..<m]
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { dp[i][0] = i * 2 }
        for j in 0...m { dp[0][j] = j * 2 }

        for i in 1...n {
            for j in 1...m {
                let matchCost = wordMatchCost(expected[i - 1].norm, expectedCanon[i - 1], spokenTokens[j - 1].normalized, spokenCanon[j - 1])
                var best = min(dp[i - 1][j - 1] + matchCost, min(dp[i - 1][j] + 2, dp[i][j - 1] + 2))
                // 2 spoken words matching 1 expected contraction (e.g., "I" + "will" == "I'll")
                if j >= 2, expectedCanon[i - 1] == spokenTokens[j - 2].normalized + spokenTokens[j - 1].normalized {
                    best = min(best, dp[i - 1][j - 2])
                }
                // 1 spoken contraction matching 2 expected words (e.g., "I'll" == "I" + "will")
                if i >= 2, expected[i - 2].norm + expected[i - 1].norm == spokenCanon[j - 1] {
                    best = min(best, dp[i - 2][j - 1])
                }
                dp[i][j] = best
            }
        }

        // Backtrack alignment
        var results = Array<ShadowingWordResult?>(repeating: nil, count: n)
        var i = n
        var j = m
        while i > 0 || j > 0 {
            if i >= 1 && j >= 2,
               expectedCanon[i - 1] == spokenTokens[j - 2].normalized + spokenTokens[j - 1].normalized,
               dp[i][j] == dp[i - 1][j - 2] {
                let state = confidenceState(min(spokenTokens[j - 2].confidence, spokenTokens[j - 1].confidence))
                results[i - 1] = ShadowingWordResult(expectedWord: expected[i - 1].display, state: state, heardWord: nil)
                i -= 1
                j -= 2
                continue
            }
            if i >= 2 && j >= 1,
               expected[i - 2].norm + expected[i - 1].norm == spokenCanon[j - 1],
               dp[i][j] == dp[i - 2][j - 1] {
                let state = confidenceState(spokenTokens[j - 1].confidence)
                results[i - 1] = ShadowingWordResult(expectedWord: expected[i - 1].display, state: state, heardWord: nil)
                results[i - 2] = ShadowingWordResult(expectedWord: expected[i - 2].display, state: state, heardWord: nil)
                i -= 2
                j -= 1
                continue
            }
            if i > 0 && j > 0 {
                let cost = wordMatchCost(expected[i - 1].norm, expectedCanon[i - 1], spokenTokens[j - 1].normalized, spokenCanon[j - 1])
                if dp[i][j] == dp[i - 1][j - 1] + cost {
                    let spoken = spokenTokens[j - 1]
                    let state: ShadowingWordState
                    switch cost {
                    // Confidence 0 means offline recognizer didn't score confidence (treat as accurate)
                    case 0: state = confidenceState(spoken.confidence)
                    case 1: state = .fuzzy
                    default: state = .missed
                    }
                    results[i - 1] = ShadowingWordResult(
                        expectedWord: expected[i - 1].display,
                        state: state,
                        heardWord: state == .accurate ? nil : spoken.raw
                    )
                    i -= 1
                    j -= 1
                    continue
                }
            }
            if i > 0 && (j == 0 || dp[i][j] == dp[i - 1][j] + 2) {
                results[i - 1] = ShadowingWordResult(expectedWord: expected[i - 1].display, state: .missed, heardWord: nil)
                i -= 1
            } else {
                j -= 1
            }
        }

        let finalTokens = results.enumerated().map { idx, item in
            item ?? ShadowingWordResult(expectedWord: expected[idx].display, state: .missed, heardWord: nil)
        }
        let weightedSum = finalTokens.reduce(0.0) { sum, item in
            switch item.state {
            case .accurate: sum + 1.0
            case .fuzzy: sum + 0.65
            case .missed: sum
            }
        }
        let rawScore = Int(((weightedSum / Double(finalTokens.count)) * 100.0).rounded())
        return ShadowingEvaluationSummary(
            score: min(max(rawScore, 0), 100),
            spokenTranscript: spokenTranscript,
            tokens: finalTokens
        )
    }

    private nonisolated static func confidenceState(_ confidence: Float) -> ShadowingWordState {
        (confidence > 0 && confidence < 0.48) ? .fuzzy : .accurate
    }

    private nonisolated static func makeSpokenTokens(
        segmentConfidences: [(word: String, confidence: Float)],
        spokenTranscript: String
    ) -> [SpokenWordToken] {
        func build<S: Sequence>(_ items: S, extract: (S.Element) -> (String, Float)) -> [SpokenWordToken] {
            items.compactMap {
                let (raw, confidence) = extract($0)
                let norm = cleanToken(raw)
                return norm.isEmpty ? nil : SpokenWordToken(raw: raw, normalized: norm, confidence: confidence)
            }
        }
        if !segmentConfidences.isEmpty {
            let mapped = build(segmentConfidences) { ($0.word, $0.confidence) }
            if !mapped.isEmpty { return mapped }
        }
        return build(spokenTranscript.components(separatedBy: .whitespacesAndNewlines)) { ($0, 0.85) }
    }

    private nonisolated static func wordMatchCost(
        _ expected: String,
        _ expectedCanon: String,
        _ spoken: String,
        _ spokenCanon: String
    ) -> Int {
        if expected == spoken || expectedCanon == spokenCanon { return 0 }
        let dist = levenshtein(expected, spoken)
        if (expected.count >= 4 && dist == 1) || (expected.count >= 7 && dist == 2) { return 1 }
        return 3
    }

    private nonisolated static func canonicalContraction(_ word: String) -> String {
        contractionMap[word] ?? word.replacingOccurrences(of: "'", with: "")
    }

    private nonisolated static func levenshtein(_ a: String, _ b: String) -> Int {
        let aChars = Array(a), bChars = Array(b)
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }
        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)
        for (i, ca) in aChars.enumerated() {
            curr[0] = i + 1
            for (j, cb) in bChars.enumerated() {
                curr[j + 1] = min(curr[j] + 1, min(prev[j + 1] + 1, prev[j] + (ca == cb ? 0 : 1)))
            }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }
}
