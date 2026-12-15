import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// A per-character lexical index (IDF-weighted CJK/Latin) over the selected reading range, built off the main actor.
actor BookReferenceSearch {
    static let shared = BookReferenceSearch()

    private struct Scene {
        let excerpt: BookExcerpt
        let voiced: Bool
        let chapterIndex: Int
        let tokens: Set<String>
    }

    private struct CachedIndex {
        let friend: BookFriend
        let contentDigest: Data
        let scenes: [Scene]
    }

    private var cachedEntries: [CachedIndex] = []
    private static let maxCachedEntries = 4

    func invalidate(bookID: UUID) {
        cachedEntries.removeAll { $0.friend.bookID == bookID }
    }

    func reference(
        for friend: BookFriend,
        manuscript: Data,
        question: String
    ) async throws -> BookReplyEvidence {
        let digest = Data(SHA256.hash(data: manuscript))
        let hasCached = cachedEntries.contains { $0.friend == friend && $0.contentDigest == digest }
        let chapters: [BookChapter]? = hasCached
            ? nil
            : try JSONDecoder().decode([BookChapter].self, from: manuscript)
        return try await reference(
            for: friend,
            chaptersProvider: { chapters ?? [] },
            contentDigest: digest,
            question: question
        )
    }

    func reference(
        for friend: BookFriend,
        manifest: [BookChapterMeta],
        question: String,
        casStore: CASBlobStore = .shared
    ) async throws -> BookReplyEvidence {
        let digestData = Data(manifest.map { "\($0.index):\($0.title.utf8.count):\($0.title):\($0.blobDigest)" }.joined(separator: "|").utf8)
        let digest = Data(SHA256.hash(data: digestData))
        let last = friend.throughChapter ?? max(0, manifest.count - 1)
        guard manifest.indices.contains(last) else { throw BookImportError.invalidBook }
        return try await reference(
            for: friend,
            chaptersProvider: {
                try BookReadingPage.chapters(from: manifest, through: last, in: casStore)
            },
            contentDigest: digest,
            question: question
        )
    }

    private func reference(
        for friend: BookFriend,
        chaptersProvider: () throws -> [BookChapter],
        contentDigest: Data,
        question: String
    ) async throws -> BookReplyEvidence {
        try Task.checkCancellation()
        let activeScenes: [Scene]
        if let hitIndex = cachedEntries.firstIndex(where: { $0.friend == friend && $0.contentDigest == contentDigest }) {
            let entry = cachedEntries.remove(at: hitIndex)
            cachedEntries.append(entry)
            activeScenes = entry.scenes
        } else {
            let chapters = try chaptersProvider()
            let scenes = try build(chapters: chapters, friend: friend)
            guard !scenes.isEmpty else { throw BookImportError.noMatches }
            if cachedEntries.count >= Self.maxCachedEntries {
                cachedEntries.removeFirst()
            }
            cachedEntries.append(CachedIndex(friend: friend, contentDigest: contentDigest, scenes: scenes))
            activeScenes = scenes
        }

        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let excludedNameTerms = Set(([friend.name] + friend.aliases).flatMap { Self.sceneTokens(in: $0) })
        let queryTerms = Self.sceneTokens(in: String(cleanQuestion.suffix(400)))
            .subtracting(excludedNameTerms)
            .sorted()
            .prefix(32)

        // IDF-weighted lexical scoring over all character scenes.
        var termDocFreq: [String: Int] = [:]
        if !queryTerms.isEmpty {
            for scene in activeScenes {
                for term in queryTerms where scene.tokens.contains(term) {
                    termDocFreq[term, default: 0] += 1
                }
            }
        }
        let totalScenes = Double(max(activeScenes.count, 1))
        var lexicalRanked: [(index: Int, score: Double)] = []
        for (i, scene) in activeScenes.enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            var score = 0.0
            for term in queryTerms where scene.tokens.contains(term) {
                let df = Double(max(termDocFreq[term] ?? 1, 1))
                let idf = 1.0 + log(max(1.0, totalScenes / df))
                score += 2.5 * idf
            }
            if score > 0 {
                if scene.voiced { score += 1.2 }
                lexicalRanked.append((i, score))
            }
        }
        lexicalRanked.sort { $0.score > $1.score }

        var scores = [Double](repeating: 0, count: activeScenes.count)
        for (rank, entry) in lexicalRanked.prefix(60).enumerated() {
            scores[entry.index] = 1.0 / (60.0 + Double(rank + 1))
        }
        for i in activeScenes.indices where activeScenes[i].voiced {
            scores[i] += 0.0025
        }

        var chosen: [BookExcerpt] = [], usedChapters = Set<Int>(), used = Set<Int>()
        while chosen.count < min(3, scores.count) {
            var best: Int?, bestValue = -1.0
            for i in scores.indices where !used.contains(i) {
                let diversity = usedChapters.contains(activeScenes[i].chapterIndex) ? 0.0 : 0.003
                let value = scores[i] + diversity
                if value > bestValue { best = i; bestValue = value }
            }
            guard let best else { break }
            used.insert(best)
            usedChapters.insert(activeScenes[best].chapterIndex)
            chosen.append(activeScenes[best].excerpt)
        }
        return BookReplyEvidence(name: friend.name, title: friend.bookTitle, excerpts: chosen)
    }

    private static func sceneTokens(in text: String) -> Set<String> {
        var tokens = PersonaMaterials.terms(in: text)
        for token in SearchTokenizer.indexText(text, maxCharacters: 2_000).split(separator: " ") where token.count >= 2 {
            tokens.insert(String(token))
        }
        return tokens
    }

    private func build(chapters: [BookChapter], friend: BookFriend) throws -> [Scene] {
        let names = ([friend.name] + friend.aliases).filter { !$0.isEmpty && $0.count <= 60 }.prefix(9)
        guard !names.isEmpty else { throw BookImportError.name }
        let alternatives = names.map { name in
            let literal = NSRegularExpression.escapedPattern(for: name)
            return name.unicodeScalars.allSatisfy(\.isASCII) ? "(?<![A-Za-z0-9_])\(literal)(?![A-Za-z0-9_])" : literal
        }.joined(separator: "|")
        let person = "(?:\(alternatives))"
        let mentioned = try NSRegularExpression(pattern: person, options: .caseInsensitive)
        let speech = try NSRegularExpression(pattern: person + #"(?:[：:]|[，,\s]*(?:(?:低声|轻声|笑着|轻轻|又)?[说问答道喊]|said\b|asked\b|replied\b))"#, options: .caseInsensitive)
        var scenes: [Scene] = []
        var cacheBytes = 0
        let last = friend.throughChapter ?? chapters.count - 1
        guard chapters.indices.contains(last) else { throw BookImportError.invalidBook }
        for chapterIndex in 0...last {
            try Task.checkCancellation()
            let chapter = chapters[chapterIndex]
            var lines = BookTextLines(chapter.text)
            var upcoming = lines.next()
            var previousStart = chapter.text.startIndex
            var lineOffset = 0
            while let line = upcoming {
                upcoming = lines.next()
                lineOffset += chapter.text[previousStart..<line.startIndex].utf16.count
                previousStart = line.startIndex
                var offset = lineOffset
                var rest = line[...]
                while !rest.isEmpty {
                    try Task.checkCancellation()
                    let chunk = rest.prefix(420)
                    let complete = chunk.endIndex == rest.endIndex
                    let body = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                    let range = NSRange(body.startIndex..., in: body)
                    if mentioned.firstMatch(in: body, range: range) != nil {
                        let leadingUTF16 = chunk.range(of: body).map { chunk[..<$0.lowerBound].utf16.count }
                            ?? chunk.prefix(while: \.isWhitespace).utf16.count
                        var excerpt = body
                        if complete, body.count < 230, let upcoming {
                            let next = upcoming.prefix(420).trimmingCharacters(in: .whitespaces)
                            if let first = next.first, "“「『\"—".contains(first) { excerpt += "\n" + next.prefix(420 - body.count - 1) }
                        }
                        let tokens = Self.sceneTokens(in: excerpt)
                        cacheBytes += excerpt.utf8.count + tokens.reduce(0) { $0 + 64 + $1.utf8.count }
                        guard scenes.count < 8_192, cacheBytes <= 16 * 1024 * 1024 else { throw BookImportError.textLimit }
                        scenes.append(Scene(
                            excerpt: BookExcerpt(
                                id: scenes.count,
                                chapter: chapter.title,
                                text: excerpt,
                                chapterIndex: chapterIndex,
                                utf16Offset: offset + leadingUTF16
                            ),
                            voiced: speech.firstMatch(in: body, range: range) != nil,
                            chapterIndex: chapterIndex,
                            tokens: tokens
                        ))
                    }
                    if complete { break }
                    let next = chunk.index(chunk.endIndex, offsetBy: -62)
                    offset += rest[..<next].utf16.count
                    rest = rest[next...]
                }
            }
        }
        return scenes
    }
}
