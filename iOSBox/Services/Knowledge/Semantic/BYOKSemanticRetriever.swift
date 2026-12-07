import Foundation
import FugueLLM
import FuguePersistence

/// BYOK remote/local embedding retrieval channel with batched SQLite vector caching and graceful fallback.
struct BYOKSemanticRetriever: Sendable {
    private let executeEmbedding: KnowledgeEmbeddingExecutor

    init(executor: @escaping KnowledgeEmbeddingExecutor = KnowledgeEmbeddingConfig.liveEmbeddingExecutor()) {
        self.executeEmbedding = executor
    }

    func retrieveHits(
        target: ResolvedEmbeddingTarget,
        query: String,
        allChunks: [KnowledgeChunk],
        storage: SearchIndexRuntime
    ) async throws -> [(String, Double)]? {
        do {
            let queryVectors = try await executeEmbedding([query], target)
            guard let rawQueryVec = queryVectors.first,
                  let unitQuery = VectorSimilarity.unitNormalized(rawQueryVec) else {
                return nil
            }
            let modelKey = target.cacheModelKey
            let batchSize = EmbeddingClient.defaultBatchSize
            var hits: [(String, Double)] = []

            for start in stride(from: 0, to: allChunks.count, by: batchSize) {
                try Task.checkCancellation()
                let slice = Array(allChunks[start..<min(start + batchSize, allChunks.count)])
                let stored = (try? await storage.passageVectors(ids: slice.map(\.chunkID), model: modelKey)) ?? [:]

                var missingIndices: [Int] = []
                var hashes: [String] = []
                hashes.reserveCapacity(slice.count)
                for (i, chunk) in slice.enumerated() {
                    let hash = SearchIndexRuntime.textHashHex(chunk.text)
                    hashes.append(hash)
                    if let cached = stored[chunk.chunkID],
                       cached.textHash == hash,
                       cached.values.count == unitQuery.count {
                        let sim = VectorSimilarity.cosineWithUnitQuery(unitQuery, candidate: cached.values)
                        if sim > 0.25 { hits.append((chunk.chunkID, sim)) }
                    } else {
                        missingIndices.append(i)
                    }
                }

                if !missingIndices.isEmpty {
                    let texts = missingIndices.map { slice[$0].text }
                    let computed = try await executeEmbedding(texts, target)
                    guard computed.count == missingIndices.count else { return nil }
                    var updates: [String: RAGStoredVector] = [:]
                    for (vecIdx, chunkIdx) in missingIndices.enumerated() {
                        let chunk = slice[chunkIdx]
                        let vec = computed[vecIdx]
                        if vec.count == unitQuery.count {
                            let sim = VectorSimilarity.cosineWithUnitQuery(unitQuery, candidate: vec)
                            if sim > 0.25 { hits.append((chunk.chunkID, sim)) }
                            updates[chunk.chunkID] = RAGStoredVector(textHash: hashes[chunkIdx], values: vec)
                        }
                    }
                    if !updates.isEmpty {
                        try? await storage.storePassageVectors(updates, model: modelKey)
                    }
                }
            }

            hits.sort { $0.1 > $1.1 }
            return hits
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Gracefully fall back to local Apple NLEmbedding when BYOK endpoint is offline/unavailable.
            return nil
        }
    }
}
