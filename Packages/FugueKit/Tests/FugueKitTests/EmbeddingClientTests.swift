import Foundation
import FugueCore
import FugueLLM
import Testing

@Suite("BYOK Embedding Client & Vector Similarity Tests")
struct EmbeddingClientTests {
    @Test("Embedding endpoint resolution handles OpenAI, Ollama, and Gemini batch paths")
    func endpointResolution() throws {
        let openAI = try EmbeddingClient.endpointURL(
            baseURL: "https://api.openai.com/v1",
            protocolType: .openAICompatible,
            modelID: "text-embedding-3-small"
        )
        #expect(openAI.absoluteString == "https://api.openai.com/v1/embeddings")

        let ollama = try EmbeddingClient.endpointURL(
            baseURL: "http://127.0.0.1:11434",
            protocolType: .openAICompatible,
            modelID: "bge-m3"
        )
        #expect(ollama.absoluteString == "http://127.0.0.1:11434/v1/embeddings")

        let gemini = try EmbeddingClient.endpointURL(
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            protocolType: .gemini,
            modelID: "gemini-embedding-001"
        )
        #expect(gemini.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-embedding-001:batchEmbedContents")

        #expect(throws: EmbeddingError.unsupportedProtocol) {
            _ = try EmbeddingClient.endpointURL(baseURL: "https://api.anthropic.com/v1", protocolType: .anthropic, modelID: "claude")
        }
    }

    @Test("OpenAI and Gemini batch embedding decoders reorder indices and validate dimensions")
    func decodeBatchEmbeddings() throws {
        let openAIJSON = """
        {"data":[
          {"index":1,"embedding":[0.0,1.0,0.0]},
          {"index":0,"embedding":[1.0,0.0,0.0]}
        ]}
        """
        let openAIVecs = try EmbeddingClient.decodeOpenAI(Data(openAIJSON.utf8), expectedCount: 2)
        #expect(openAIVecs == [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]])

        let geminiJSON = """
        {"embeddings":[
          {"values":[0.6,0.8]},
          {"values":[0.0,1.0]}
        ]}
        """
        let geminiVecs = try EmbeddingClient.decodeGemini(Data(geminiJSON.utf8), expectedCount: 2)
        #expect(geminiVecs.count == 2)
        #expect(abs(VectorSimilarity.cosineSimilarity(geminiVecs[0], geminiVecs[1]) - 0.8) < 0.0001)
    }

    @Test("Accelerate unit-normalized cosine matches full cosine similarity")
    func accelerateVectorSimilarity() throws {
        let query: [Float] = [3, 4, 0]
        let candidate: [Float] = [6, 8, 0]
        let ortho: [Float] = [0, 0, 5]
        let unitQ = try #require(VectorSimilarity.unitNormalized(query))
        #expect(abs(VectorSimilarity.cosineWithUnitQuery(unitQ, candidate: candidate) - 1.0) < 0.0001)
        #expect(abs(VectorSimilarity.cosineWithUnitQuery(unitQ, candidate: ortho) - 0.0) < 0.0001)
    }

    @Test("EmbeddingClient rejects insecure public HTTP and malformed model paths, and validates dimensions")
    func endpointSecurityAndResponseValidation() throws {
        #expect(throws: EmbeddingError.invalidEndpoint) {
            _ = try EmbeddingClient.endpointURL(baseURL: "http://api.example.com/v1", protocolType: .openAICompatible, modelID: "text-embedding-3-small")
        }
        #expect(throws: EmbeddingError.invalidEndpoint) {
            _ = try EmbeddingClient.endpointURL(baseURL: "https://generativelanguage.googleapis.com/v1beta", protocolType: .gemini, modelID: "../evil")
        }
        let nonFinite = Data(#"{"data":[{"index":0,"embedding":[0.1,1e40]}]}"#.utf8)
        #expect(throws: EmbeddingError.invalidResponse) {
            _ = try EmbeddingClient.decodeOpenAI(nonFinite, expectedCount: 1)
        }
        let inconsistentDims = Data(#"{"data":[{"index":0,"embedding":[0.1,0.2]},{"index":1,"embedding":[0.3]}]}"#.utf8)
        #expect(throws: EmbeddingError.dimensionMismatch) {
            _ = try EmbeddingClient.decodeOpenAI(inconsistentDims, expectedCount: 2)
        }
    }
}
