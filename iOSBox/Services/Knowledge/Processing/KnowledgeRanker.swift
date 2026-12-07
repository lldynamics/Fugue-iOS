import Foundation

/// Reciprocal Rank Fusion (RRF), phrase-bonus scoring, and document/section-diverse passage selection.
enum KnowledgeRanker {
    static let rrfK = 60.0

    static func scoreLexical(
        lexicalIDs: [String],
        chunkByID: [String: KnowledgeChunk],
        phrase: String
    ) -> [String: Double] {
        var phraseBonusIDs = Set<String>()
        if phrase.count >= 4 {
            for cid in lexicalIDs {
                if let chunk = chunkByID[cid],
                   chunk.text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    phraseBonusIDs.insert(cid)
                }
            }
        }

        var scoresByID: [String: Double] = [:]
        for (rank, id) in lexicalIDs.enumerated() {
            scoresByID[id, default: 0] += 1.0 / (rrfK + Double(rank + 1))
        }
        let phraseBonus = 0.35 / (rrfK + 1.0)
        for id in phraseBonusIDs {
            scoresByID[id, default: 0] += phraseBonus
        }
        return scoresByID
    }

    static func fuseSemanticHits(
        _ hits: [(String, Double)],
        into scoresByID: inout [String: Double],
        limit: Int = 60
    ) {
        for (rank, hit) in hits.prefix(limit).enumerated() {
            scoresByID[hit.0, default: 0] += hit.1 / (rrfK + Double(rank + 1))
        }
    }

    static func selectDiversePassages(
        chunks: [KnowledgeChunk],
        scoresByID: [String: Double],
        maxPassages: Int,
        docBonus: Double,
        sectionBonus: Double
    ) -> [KnowledgePassage] {
        struct SectionKey: Hashable {
            let volumeID: UUID
            let sectionIndex: Int
        }

        let candidates = chunks.compactMap { chunk -> (chunk: KnowledgeChunk, base: Double)? in
            guard let base = scoresByID[chunk.chunkID], base > 0 else { return nil }
            return (chunk, base)
        }
        let targetCount = min(maxPassages, candidates.count)
        var chosen: [KnowledgePassage] = []
        chosen.reserveCapacity(targetCount)
        var usedChunkIDs = Set<String>()
        var usedSections = Set<SectionKey>()
        var usedDocuments = Set<UUID>()

        while chosen.count < targetCount {
            var bestChunk: KnowledgeChunk?
            var bestVal = -1.0
            for candidate in candidates {
                let chunk = candidate.chunk
                guard !usedChunkIDs.contains(chunk.chunkID) else { continue }
                let sectionKey = SectionKey(volumeID: chunk.volumeID, sectionIndex: chunk.sectionIndex)
                let dBonus = usedDocuments.contains(chunk.volumeID) ? 0.0 : docBonus
                let sBonus = usedSections.contains(sectionKey) ? 0.0 : sectionBonus
                let val = candidate.base + dBonus + sBonus
                if val > bestVal {
                    bestVal = val
                    bestChunk = chunk
                }
            }
            guard let winner = bestChunk else { break }
            usedChunkIDs.insert(winner.chunkID)
            usedDocuments.insert(winner.volumeID)
            usedSections.insert(SectionKey(volumeID: winner.volumeID, sectionIndex: winner.sectionIndex))
            chosen.append(KnowledgePassage(
                id: chosen.count + 1,
                volumeID: winner.volumeID,
                documentTitle: winner.documentTitle,
                sectionTitle: winner.sectionTitle,
                excerpt: winner.text,
                chapterIndex: winner.sectionIndex,
                utf16Offset: winner.utf16Offset
            ))
        }
        return chosen
    }
}
