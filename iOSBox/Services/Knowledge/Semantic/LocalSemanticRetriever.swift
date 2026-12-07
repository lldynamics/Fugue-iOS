import Foundation
import FuguePersistence

/// On-device semantic retrieval channel backed by Apple `NLEmbedding` / `NLContextualEmbedding`,
/// persisted Float32 vector caching in `SearchIndexRuntime`, and Chinese word-vector shortlist reranking.
struct LocalSemanticRetriever: Sendable {
    private let semantics = PassageSemantics()

    func retrieveHits(
        query: String,
        allChunks: [KnowledgeChunk],
        chunkByID: [String: KnowledgeChunk],
        lexicalIDs: [String],
        storage: SearchIndexRuntime
    ) async throws -> [(String, Double)] {
        let scorer = semantics.scorer(for: query)
        var hits: [(String, Double)] = []
        for start in stride(from: 0, to: allChunks.count, by: 48) {
            let batch = allChunks[start..<min(start + 48, allChunks.count)]
            let stored: [String: RAGStoredVector]
            if let model = scorer.model {
                stored = try await storage.passageVectors(ids: batch.map(\.chunkID), model: model)
            } else {
                stored = [:]
            }
            var updates: [String: RAGStoredVector] = [:]
            for chunk in batch {
                try Task.checkCancellation()
                let row = stored[chunk.chunkID]
                let textHash = SearchIndexRuntime.textHashHex(chunk.text)
                let result = scorer.evaluate(chunk.text, row?.textHash == textHash ? row?.values : nil)
                if result.score > 0.48 {
                    hits.append((chunk.chunkID, result.score))
                }
                if let vector = result.computed {
                    updates[chunk.chunkID] = RAGStoredVector(textHash: textHash, values: vector)
                }
            }
            if let model = scorer.model, !updates.isEmpty {
                try await storage.storePassageVectors(updates, model: model)
            }
        }
        hits.sort { $0.1 > $1.1 }

        if let wordScore = PassageSemantics.chineseWordScore(for: query) {
            let lexical = Set(lexicalIDs)
            hits = try hits.enumerated().compactMap { index, hit in
                guard index < 120 || lexical.contains(hit.0) else { return nil }
                try Task.checkCancellation()
                guard hit.1 < 1, let text = chunkByID[hit.0]?.text else { return hit }
                let words = wordScore(text) ?? 0
                return (hit.0, 0.15 * hit.1 + 0.85 * words)
            }
            hits.sort { $0.1 > $1.1 }
        }
        return hits
    }
}
