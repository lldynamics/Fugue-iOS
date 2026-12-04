import Foundation
import FugueCore
import FuguePersistence
import SwiftData
import UIKit

/// Composition root actor for local hybrid knowledge retrieval (SQLite FTS5 BM25 + BYOK / on-device
/// semantic vectors + exact identifier matching), byte-budgeted chunk caching, and unified book
/// invalidation across RAG storage, in-memory caches, and `BookReferenceSearch`.
actor KnowledgeRuntime {
    static let shared = KnowledgeRuntime(
        storage: .shared,
        casStore: .shared,
        bookReferences: .shared
    )

    static let defaultMaxCachedTextBytes = KnowledgeChunkCache.defaultMaxCachedTextBytes

    let storage: SearchIndexRuntime
    let casStore: CASBlobStore
    let bookReferences: BookReferenceSearch

    private nonisolated let cachedVolumeIDs: KnowledgeCachedVolumeSet
    private let cache: KnowledgeChunkCache
    private let byokRetriever: BYOKSemanticRetriever
    private let localRetriever: LocalSemanticRetriever
    private let memoryWarningObserver = NotificationObserverToken()

    init(
        storage: SearchIndexRuntime = SearchIndexRuntime(databaseURL: nil),
        casStore: CASBlobStore = .shared,
        bookReferences: BookReferenceSearch = BookReferenceSearch(),
        maxCachedTextBytes: Int = KnowledgeRuntime.defaultMaxCachedTextBytes,
        embeddingExecutor: @escaping KnowledgeEmbeddingExecutor = KnowledgeEmbeddingConfig.liveEmbeddingExecutor()
    ) {
        self.storage = storage
        self.casStore = casStore
        self.bookReferences = bookReferences
        let idSet = KnowledgeCachedVolumeSet()
        self.cachedVolumeIDs = idSet
        self.cache = KnowledgeChunkCache(maxCachedTextBytes: maxCachedTextBytes, cachedVolumeIDs: idSet)
        self.byokRetriever = BYOKSemanticRetriever(executor: embeddingExecutor)
        self.localRetriever = LocalSemanticRetriever()
        self.memoryWarningObserver.attach(
            name: UIApplication.didReceiveMemoryWarningNotification
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.evictAllCachedChunks() }
        }
    }

    deinit {
        memoryWarningObserver.invalidate()
    }

    var cachedVolumeCount: Int { cache.cachedVolumeCount }
    var cachedTextBytes: Int { cache.totalCachedBytes }

    nonisolated func isCached(_ volumeID: UUID) -> Bool {
        cachedVolumeIDs.contains(volumeID)
    }

    func evictAllCachedChunks() {
        cache.evictAll()
    }

    func invalidate(volumeID: UUID) async {
        cache.invalidate(volumeID: volumeID)
        try? await storage.removeRAGVolume(volumeID)
    }

    /// Coordinated invalidation across chunk cache, persisted RAG vectors, `BookReferenceSearch`,
    /// and optionally the global FTS book index (on book deletion).
    func invalidateBook(_ volumeID: UUID, removeFromPersistentIndex: Bool) async {
        cache.invalidate(volumeID: volumeID)
        await bookReferences.invalidate(bookID: volumeID)
        if removeFromPersistentIndex {
            await storage.removeBookVolume(volumeID: volumeID)
        } else {
            try? await storage.removeRAGVolume(volumeID)
        }
    }

    @MainActor
    static func snapshots(
        for volumeIDs: [UUID],
        in context: ModelContext,
        skipCachedIn runtime: KnowledgeRuntime? = nil
    ) -> [KnowledgeDocumentSnapshot] {
        guard !volumeIDs.isEmpty else { return [] }
        let uniqueIDs = Array(NSOrderedSet(array: volumeIDs)) as? [UUID] ?? volumeIDs
        let limitedIDs = Array(uniqueIDs.prefix(12))
        let allVolumes = (try? context.fetch(FetchDescriptor<BookVolume>())) ?? []
        let byID = Dictionary(uniqueKeysWithValues: allVolumes.map { ($0.id, $0) })
        return limitedIDs.compactMap { id in
            guard let vol = byID[id] else { return nil }
            let isCached = runtime?.isCached(id) == true
            return KnowledgeDocumentSnapshot(
                id: vol.id,
                title: vol.title,
                manuscript: nil,
                manifest: isCached ? nil : vol.chapterManifest
            )
        }
    }

    func retrieve(
        from documents: [KnowledgeDocumentSnapshot],
        query: String,
        maxPassages: Int = 5,
        chapterLimits: [UUID: Int] = [:],
        semantic: Bool = false,
        embeddingTarget: ResolvedEmbeddingTarget? = nil
    ) async throws -> KnowledgeEvidence {
        try await retrieveCheckingCache(
            from: documents,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits,
            semantic: semantic,
            embeddingTarget: embeddingTarget
        ).evidence
    }

    /// Unified two-pass retrieval helper: uses pre-built snapshots (which may omit manifests for warm volumes),
    /// and if concurrent LRU eviction dropped any volume in flight, invokes `reloadMissing` once and retries.
    func retrieveWithCacheRetry(
        initialSnapshots: [KnowledgeDocumentSnapshot],
        query: String,
        maxPassages: Int = 5,
        chapterLimits: [UUID: Int] = [:],
        semantic: Bool = false,
        embeddingTarget: ResolvedEmbeddingTarget? = nil,
        reloadMissing: @Sendable ([UUID]) async -> [KnowledgeDocumentSnapshot]
    ) async throws -> KnowledgeEvidence {
        let firstPass = try await retrieveCheckingCache(
            from: initialSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits,
            semantic: semantic,
            embeddingTarget: embeddingTarget
        )
        guard !firstPass.missingVolumeIDs.isEmpty else {
            return firstPass.evidence
        }
        let reloadedList = await reloadMissing(firstPass.missingVolumeIDs)
        guard !reloadedList.isEmpty else {
            return firstPass.evidence
        }
        let missedSet = Set(firstPass.missingVolumeIDs)
        let reloadedByID = Dictionary(uniqueKeysWithValues: reloadedList.map { ($0.id, $0) })
        let mergedSnapshots = initialSnapshots.map { doc in
            missedSet.contains(doc.id) ? (reloadedByID[doc.id] ?? doc) : doc
        }
        return try await retrieve(
            from: mergedSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits,
            semantic: semantic,
            embeddingTarget: embeddingTarget
        )
    }

    /// Returns both the retrieved evidence and any volume IDs whose chunks were evicted between
    /// `snapshots(skipCachedIn:)` and actor execution so callers can retry those specific volumes.
    func retrieveCheckingCache(
        from documents: [KnowledgeDocumentSnapshot],
        query: String,
        maxPassages: Int = 5,
        chapterLimits: [UUID: Int] = [:],
        semantic: Bool = false,
        embeddingTarget: ResolvedEmbeddingTarget? = nil
    ) async throws -> (evidence: KnowledgeEvidence, missingVolumeIDs: [UUID]) {
        try Task.checkCancellation()
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxPassages > 0, !documents.isEmpty, cleanQuery.contains(where: { $0.isLetter || $0.isNumber }) else {
            return (KnowledgeEvidence(query: cleanQuery, passages: []), [])
        }

        // 1. Hydrate/chunk all requested volumes and persist into SQLite FTS5.
        let hydrated = try await resolveChunks(for: documents, chapterLimits: chapterLimits)
        guard !hydrated.allChunks.isEmpty else {
            return (KnowledgeEvidence(query: cleanQuery, passages: []), hydrated.missingIDs)
        }

        let allChunks = hydrated.allChunks
        let chunkByID = Dictionary(allChunks.map { ($0.chunkID, $0) }, uniquingKeysWith: { first, _ in first })
        let searchText = String(cleanQuery.suffix(450))
        let phrase = String(cleanQuery.suffix(120)).trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Strict identifier fast-path (product codes / error codes like XK-9042, QXJ7349).
        if let identifiers = KnowledgeIdentifierMatcher.identifierPattern(in: searchText) {
            let scored = try KnowledgeIdentifierMatcher.scoreByExactIdentifiers(
                chunks: allChunks,
                identifiers: identifiers,
                phrase: phrase,
                terms: Array(PersonaMaterials.terms(in: searchText).sorted().prefix(32))
            )
            let chosen = KnowledgeRanker.selectDiversePassages(
                chunks: allChunks,
                scoresByID: scored,
                maxPassages: maxPassages,
                docBonus: 1.4,
                sectionBonus: 0.8
            )
            return (KnowledgeEvidence(query: cleanQuery, passages: chosen), hydrated.missingIDs)
        }

        // 3. Channel A: Persisted SQLite FTS5 BM25 lexical retrieval (strict AND + relaxed OR fallback).
        let lexicalIDs = await fetchLexicalCandidateIDs(
            activeVolumeIDs: hydrated.activeVolumeIDs,
            searchText: searchText,
            chapterLimits: chapterLimits,
            maxPassages: maxPassages
        )
        var scoresByID = KnowledgeRanker.scoreLexical(
            lexicalIDs: lexicalIDs,
            chunkByID: chunkByID,
            phrase: phrase
        )

        // 4. Channel B (optional): Semantic vector retrieval (BYOK with on-device NLEmbedding fallback).
        if semantic {
            if let embeddingTarget, let byokHits = await byokRetriever.retrieveHits(
                target: embeddingTarget,
                query: searchText,
                allChunks: allChunks,
                storage: storage
            ) {
                KnowledgeRanker.fuseSemanticHits(byokHits, into: &scoresByID)
            } else {
                let localHits = try await localRetriever.retrieveHits(
                    query: searchText,
                    allChunks: allChunks,
                    chunkByID: chunkByID,
                    lexicalIDs: lexicalIDs,
                    storage: storage
                )
                KnowledgeRanker.fuseSemanticHits(localHits, into: &scoresByID)
            }
        }

        let chosen = KnowledgeRanker.selectDiversePassages(
            chunks: allChunks,
            scoresByID: scoresByID,
            maxPassages: maxPassages,
            docBonus: 0.0045,
            sectionBonus: 0.0025
        )
        return (KnowledgeEvidence(query: cleanQuery, passages: chosen), hydrated.missingIDs)
    }

    /// Race-free `@MainActor` retrieval helper: skips faulting cached manuscripts on `@MainActor`,
    /// and if concurrent LRU eviction invalidated any volume in flight, reloads only the missed volumes once.
    @MainActor
    static func retrieve(
        volumeIDs: [UUID],
        in context: ModelContext,
        query: String,
        maxPassages: Int = 5,
        chapterLimits: [UUID: Int] = [:],
        runtime: KnowledgeRuntime = .shared
    ) async throws -> KnowledgeEvidence {
        let initialSnapshots = snapshots(for: volumeIDs, in: context, skipCachedIn: runtime)
        guard !initialSnapshots.isEmpty else {
            return KnowledgeEvidence(query: query, passages: [])
        }
        let firstPass = try await runtime.retrieveCheckingCache(
            from: initialSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits
        )
        guard !firstPass.missingVolumeIDs.isEmpty else {
            return firstPass.evidence
        }
        let missedSet = Set(firstPass.missingVolumeIDs)
        let reloaded = Dictionary(
            uniqueKeysWithValues: snapshots(for: firstPass.missingVolumeIDs, in: context, skipCachedIn: nil).map { ($0.id, $0) }
        )
        let mergedSnapshots = initialSnapshots.map { doc in
            missedSet.contains(doc.id) ? (reloaded[doc.id] ?? doc) : doc
        }
        return try await runtime.retrieve(
            from: mergedSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits
        )
    }

    // MARK: - Internal Hydration & Lexical Helpers

    private struct ResolvedChunks {
        var allChunks: [KnowledgeChunk] = []
        var missingIDs: [UUID] = []
        var activeVolumeIDs: [UUID] = []
    }

    private func resolveChunks(
        for documents: [KnowledgeDocumentSnapshot],
        chapterLimits: [UUID: Int]
    ) async throws -> ResolvedChunks {
        var resolved = ResolvedChunks()
        var seenDocIDs = Set<UUID>()

        for doc in documents where seenDocIDs.insert(doc.id).inserted {
            try Task.checkCancellation()
            let chunks: [KnowledgeChunk]
            let startEpoch = cache.captureEpoch(for: doc.id)

            if let cached = cache.chunks(for: doc.id) {
                chunks = cached
            } else if (try? await storage.hasRAGVolume(doc.id)) == true, doc.manuscript == nil, doc.manifest == nil {
                if let manifest = cache.manifest(for: doc.id),
                   cache.isVolumeEpochCurrent(startEpoch, for: doc.id),
                   let storedMeta = try? await storage.fetchRAGChunkMetadata(volumeIDs: [doc.id]),
                   !storedMeta.isEmpty {
                    let loadedChapters = BookChapterCASHelper.loadChapters(manifest: manifest, from: casStore)
                    let restored = KnowledgeChunker.restoreChunks(from: storedMeta, chapters: loadedChapters)
                    if !restored.isEmpty {
                        cache.store(restored, for: doc.id, ifCurrent: startEpoch)
                        chunks = restored
                    } else {
                        resolved.missingIDs.append(doc.id)
                        continue
                    }
                } else {
                    resolved.missingIDs.append(doc.id)
                    continue
                }
            } else if doc.manuscript != nil || doc.manifest != nil {
                let built = try await ensurePersistedChunks(for: doc)
                cache.store(built, for: doc.id, ifCurrent: startEpoch)
                chunks = built
            } else {
                resolved.missingIDs.append(doc.id)
                continue
            }

            resolved.activeVolumeIDs.append(doc.id)
            if let limit = chapterLimits[doc.id] {
                resolved.allChunks.append(contentsOf: chunks.filter { $0.sectionIndex <= limit })
            } else {
                resolved.allChunks.append(contentsOf: chunks)
            }
        }

        return resolved
    }

    private func fetchLexicalCandidateIDs(
        activeVolumeIDs: [UUID],
        searchText: String,
        chapterLimits: [UUID: Int],
        maxPassages: Int
    ) async -> [String] {
        let strictLexical = (try? await storage.searchRAGLexical(
            volumeIDs: activeVolumeIDs,
            query: searchText,
            chapterLimits: chapterLimits,
            useOR: false,
            limit: 60
        )) ?? []

        var lexicalIDs = strictLexical.map(\.chunkID)
        var seenLexical = Set(lexicalIDs)

        if lexicalIDs.count < max(maxPassages * 3, 15) {
            let relaxedLexical = (try? await storage.searchRAGLexical(
                volumeIDs: activeVolumeIDs,
                query: searchText,
                chapterLimits: chapterLimits,
                useOR: true,
                limit: 60
            )) ?? []
            for item in relaxedLexical where seenLexical.insert(item.chunkID).inserted {
                lexicalIDs.append(item.chunkID)
            }
        }
        return lexicalIDs
    }

    private func loadChapters(for doc: KnowledgeDocumentSnapshot) -> [BookChapter] {
        if let manifest = doc.manifest, !manifest.isEmpty {
            cache.setManifest(manifest, for: doc.id)
            let chapters = BookChapterCASHelper.loadChapters(manifest: manifest, from: casStore)
            return chapters.count == manifest.count ? chapters : []
        }
        if let manuscript = doc.manuscript, !manuscript.isEmpty {
            let decoded = (try? JSONDecoder().decode([BookChapter].self, from: manuscript)) ?? []
            if !decoded.isEmpty, let manifest = try? BookChapterCASHelper.shardChapters(decoded, into: casStore) {
                cache.setManifest(manifest, for: doc.id)
            }
            return decoded
        }
        return []
    }

    private func ensurePersistedChunks(for doc: KnowledgeDocumentSnapshot) async throws -> [KnowledgeChunk] {
        let contentHash = KnowledgeChunker.contentHash(for: doc)
        let chapters = loadChapters(for: doc)
        if (try? await storage.isRAGVolumeUpToDate(volumeID: doc.id, contentHash: contentHash)) == true {
            let stored = (try? await storage.fetchRAGChunkMetadata(volumeIDs: [doc.id])) ?? []
            if !stored.isEmpty {
                return KnowledgeChunker.restoreChunks(from: stored, chapters: chapters)
            }
        }

        let built = KnowledgeChunker.buildChunks(volumeID: doc.id, documentTitle: doc.title, chapters: chapters)
        let toStore = KnowledgeChunker.toStoredChunks(built)
        try? await storage.storeRAGVolume(
            volumeID: doc.id,
            title: doc.title,
            contentHash: contentHash,
            chunks: toStore
        )
        return built
    }
}
