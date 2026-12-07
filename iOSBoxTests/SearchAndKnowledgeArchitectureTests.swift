import Foundation
import FugueCore
import FugueLLM
import FuguePersistence
import SwiftData
import Testing
import os
@testable import iOSBox

@Suite("Search & Knowledge Layered Architecture", .serialized)
@MainActor
struct SearchAndKnowledgeArchitectureTests {
    @Test("KnowledgeChunker preserves exact UTF-16 offsets across multi-byte CJK and emoji text")
    func chunkerPreservesExactUTF16Offsets() {
        let volID = UUID()
        let chapterText = "   第一章开篇内容。这里包含 emoji 🚀 与中文句子，用于验证切片边界与精确 UTF-16 偏移量。" +
            String(repeating: "分布式一致性协议在多副本环境中保证线性一致性与容错恢复。", count: 20)
        let chapters = [BookChapter(title: "第一章", text: chapterText)]

        let chunks = KnowledgeChunker.buildChunks(volumeID: volID, documentTitle: "技术手记", chapters: chapters)
        #expect(chunks.count >= 2)
        for chunk in chunks {
            let sliced = BookChapterCASHelper.sliceUTF16Text(
                chapterText: chapterText,
                utf16Offset: chunk.utf16Offset,
                utf16Length: chunk.text.utf16.count
            )
            #expect(sliced == chunk.text)
        }
    }

    @Test("KnowledgeIdentifierMatcher matches strict product/error codes while ignoring units and version tags")
    func identifierMatcherDistinguishesCodesFromUnits() throws {
        #expect(KnowledgeIdentifierMatcher.isStrictIdentifierToken("XK-9042"))
        #expect(KnowledgeIdentifierMatcher.isStrictIdentifierToken("FZ-17"))
        #expect(KnowledgeIdentifierMatcher.isStrictIdentifierToken("QXJ7349"))

        #expect(!KnowledgeIdentifierMatcher.isStrictIdentifierToken("4K"))
        #expect(!KnowledgeIdentifierMatcher.isStrictIdentifierToken("100MB"))
        #expect(!KnowledgeIdentifierMatcher.isStrictIdentifierToken("60fps"))
        #expect(!KnowledgeIdentifierMatcher.isStrictIdentifierToken("v2.0"))
        #expect(!KnowledgeIdentifierMatcher.isStrictIdentifierToken("sha256"))

        let regex = try #require(KnowledgeIdentifierMatcher.identifierPattern(in: "请问故障码 XK-9042 的处置步骤是什么？"))
        let volID = UUID()
        let chunks = [
            KnowledgeChunk(chunkID: "c1", volumeID: volID, documentTitle: "运维手册", sectionIndex: 0, sectionTitle: "常见告警", text: "出现 XK-9042 时请立即切换主备链路。", utf16Offset: 0),
            KnowledgeChunk(chunkID: "c2", volumeID: volID, documentTitle: "运维手册", sectionIndex: 1, sectionTitle: "普通说明", text: "出现 XK-90420 时无需人工干预。", utf16Offset: 0)
        ]
        let scores = try KnowledgeIdentifierMatcher.scoreByExactIdentifiers(chunks: chunks, identifiers: regex, phrase: "XK-9042", terms: ["处置"])
        #expect((scores["c1"] ?? 0) > 0)
        #expect(scores["c2"] == nil)
    }

    @Test("KnowledgeRanker fuses lexical and semantic scores with document and section diversity")
    func rankerFusesAndDiversifiesPassages() {
        let volA = UUID()
        let volB = UUID()
        let chunks = [
            KnowledgeChunk(chunkID: "a0", volumeID: volA, documentTitle: "BookA", sectionIndex: 0, sectionTitle: "S0", text: "Exact phrase match alpha", utf16Offset: 0),
            KnowledgeChunk(chunkID: "a1", volumeID: volA, documentTitle: "BookA", sectionIndex: 0, sectionTitle: "S0", text: "Second chunk same section", utf16Offset: 40),
            KnowledgeChunk(chunkID: "b0", volumeID: volB, documentTitle: "BookB", sectionIndex: 0, sectionTitle: "S0", text: "Cross book supporting evidence", utf16Offset: 0)
        ]
        let byID = Dictionary(uniqueKeysWithValues: chunks.map { ($0.chunkID, $0) })
        var scores = KnowledgeRanker.scoreLexical(lexicalIDs: ["a0", "a1", "b0"], chunkByID: byID, phrase: "exact phrase")
        KnowledgeRanker.fuseSemanticHits([("b0", 0.92), ("a0", 0.85)], into: &scores)

        let selected = KnowledgeRanker.selectDiversePassages(
            chunks: chunks,
            scoresByID: scores,
            maxPassages: 2,
            docBonus: 0.0045,
            sectionBonus: 0.0025
        )
        #expect(selected.count == 2)
        #expect(Set(selected.map(\.volumeID)) == [volA, volB])
    }

    @Test("KnowledgeChunkCache enforces byte budget and epoch guards against stale async writes")
    func chunkCacheEpochGuardAndEviction() {
        let idSet = KnowledgeCachedVolumeSet()
        let cache = KnowledgeChunkCache(maxCachedTextBytes: 120, cachedVolumeIDs: idSet)
        let volA = UUID()
        let volB = UUID()

        let epochBefore = cache.captureEpoch(for: volA)
        cache.invalidate(volumeID: volA)
        // Stale hydration captured before invalidation must NOT repopulate cache.
        cache.store([
            KnowledgeChunk(chunkID: "a0", volumeID: volA, documentTitle: "A", sectionIndex: 0, sectionTitle: "S", text: String(repeating: "a", count: 40), utf16Offset: 0)
        ], for: volA, ifCurrent: epochBefore)
        #expect(!idSet.contains(volA))
        #expect(cache.cachedVolumeCount == 0)

        let freshEpochA = cache.captureEpoch(for: volA)
        cache.store([
            KnowledgeChunk(chunkID: "a0", volumeID: volA, documentTitle: "A", sectionIndex: 0, sectionTitle: "S", text: String(repeating: "a", count: 80), utf16Offset: 0)
        ], for: volA, ifCurrent: freshEpochA)
        #expect(idSet.contains(volA))

        let freshEpochB = cache.captureEpoch(for: volB)
        cache.store([
            KnowledgeChunk(chunkID: "b0", volumeID: volB, documentTitle: "B", sectionIndex: 0, sectionTitle: "S", text: String(repeating: "b", count: 80), utf16Offset: 0)
        ], for: volB, ifCurrent: freshEpochB)
        #expect(!idSet.contains(volA))
        #expect(idSet.contains(volB))
        #expect(cache.cachedVolumeCount == 1)
    }

    @Test("KnowledgeRuntime.invalidateBook coordinates chunk cache, RAG index, BookReferenceSearch, and global FTS")
    func knowledgeRuntimeCoordinatedBookInvalidation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("knowledge-arch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cas = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas"))
        let storage = SearchIndexRuntime(databaseURL: dir.appendingPathComponent("search.sqlite"))
        let bookRefs = BookReferenceSearch()
        let runtime = KnowledgeRuntime(
            storage: storage,
            casStore: cas,
            bookReferences: bookRefs
        )

        let chapters = [
            BookChapter(title: "第一章", text: "林舟在渡口提起旧灯笼，说今晚雾气很重。"),
            BookChapter(title: "第二章", text: "林舟在山门前发现了那把青铜钥匙。")
        ]
        let manifest = try BookChapterCASHelper.shardChapters(chapters, into: cas)
        let bookID = UUID()

        try await storage.indexBookVolume(volumeID: bookID, title: "雾港手记", importedAt: .now, manifest: manifest, store: cas)
        let doc = KnowledgeDocumentSnapshot(id: bookID, title: "雾港手记", manuscript: nil, manifest: manifest)
        let ev = try await runtime.retrieve(from: [doc], query: "青铜钥匙")
        #expect(ev.passages.first?.sectionTitle == "第二章")
        #expect(runtime.isCached(bookID))

        let friend = BookFriend(bookID: bookID, bookTitle: "雾港手记", name: "林舟", aliases: [], throughChapter: 1)
        let refBefore = try await bookRefs.reference(for: friend, manifest: manifest, question: "钥匙", casStore: cas)
        #expect(!refBefore.excerpts.isEmpty)

        // Unified invalidation with persistent removal clears every layer simultaneously.
        await runtime.invalidateBook(bookID, removeFromPersistentIndex: true)
        #expect(!runtime.isCached(bookID))
        let stats = await storage.stats()
        #expect(stats.bookChunkCount == 0)
        #expect(stats.ragVolumeCount == 0)
        #expect(stats.ragChunkCount == 0)
    }

    @Test("A missing chapter cannot shift evidence or poison the cache after the file is restored")
    func missingChapterRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cas = CASBlobStore(rootDirectory: dir)
        let runtime = KnowledgeRuntime(casStore: cas)
        let id = UUID()
        let chapters = [BookChapter(title: "First", text: "alpha"),
                        BookChapter(title: "Second", text: "beta")]
        let manifest = try BookChapterCASHelper.shardChapters(chapters, into: cas)
        let book = BookVolume(id: id, title: "Book", chapterManifest: manifest)
        let previousManifest = book.chapterManifest
        book.manuscript = Data("invalid".utf8)
        #expect(book.chapterManifest == previousManifest)
        let doc = KnowledgeDocumentSnapshot(id: id, title: "Book", manuscript: nil, manifest: manifest)
        _ = try await runtime.retrieve(from: [doc], query: "alpha")
        await runtime.evictAllCachedChunks()
        try FileManager.default.removeItem(at: cas.fileURL(forDigest: manifest[0].blobDigest))
        let stub = KnowledgeDocumentSnapshot(id: id, title: "Book", manuscript: nil)
        for snapshot in [stub, doc] {
            await #expect(throws: BookImportError.self) {
                _ = try await runtime.retrieve(from: [snapshot], query: "alpha")
            }
            #expect(!runtime.isCached(id))
        }
        _ = try cas.storeText(chapters[0].text)
        let result = try await runtime.retrieve(from: [doc], query: "beta")
        #expect(result.passages.first?.chapterIndex == 1)
        #expect(result.passages.first?.excerpt == "beta")
    }

    @Test("KnowledgeRuntime.retrieveWithCacheRetry recovers cleanly from mid-flight eviction and AppEnvironment wires SearchRuntime")
    func retrieveWithCacheRetryAndAppEnvironmentWiring() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("knowledge-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cas = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas"))
        let index = SearchIndexRuntime(databaseURL: nil)
        let searchRuntime = SearchRuntime(index: index, bookStore: cas)
        let knowledgeRuntime = KnowledgeRuntime(storage: index, casStore: cas)
        let env = AppEnvironment(
            casStore: cas,
            search: searchRuntime,
            knowledge: knowledgeRuntime,
            presetKnowledge: PresetKnowledgeStore(fileURL: nil)
        )
        #expect(env.search === searchRuntime)
        #expect(env.knowledge === knowledgeRuntime)
        #expect(env.chat.mutations.searchIndexer === searchRuntime.indexer)

        let bookID = UUID()
        let chapters = [BookChapter(title: "规范", text: "跨区故障切换目标时间为 12 秒。")]
        let manifest = try BookChapterCASHelper.shardChapters(chapters, into: cas)
        let fullDoc = KnowledgeDocumentSnapshot(id: bookID, title: "规范", manuscript: nil, manifest: manifest)
        let coldStub = KnowledgeDocumentSnapshot(id: bookID, title: "规范", manuscript: nil, manifest: nil)

        let reloadCalls = OSAllocatedUnfairLock(initialState: 0)
        let evidence = try await knowledgeRuntime.retrieveWithCacheRetry(
            initialSnapshots: [coldStub],
            query: "故障切换"
        ) { missing in
            #expect(missing == [bookID])
            reloadCalls.withLock { $0 += 1 }
            return [fullDoc]
        }
        #expect(reloadCalls.withLock { $0 } == 1)
        #expect(evidence.passages.first?.excerpt.contains("12 秒") == true)
    }
}
