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
        let limitedIDs = Array(uniqueIDs.prefix(PresetKnowledgeStore.maximumBoundVolumes))
        let descriptor = FetchDescriptor<BookVolume>(predicate: #Predicate { limitedIDs.contains($0.id) })
        let volumes = (try? context.fetch(descriptor)) ?? []
        let byID = Dictionary(uniqueKeysWithValues: volumes.map { ($0.id, $0) })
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
        requireAllVolumes: Bool = false,
        reloadMissing: @Sendable ([UUID]) async -> [KnowledgeDocumentSnapshot]
    ) async throws -> KnowledgeEvidence {
        let firstPass = try await retrieveCheckingCache(
            from: initialSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits,
            semantic: semantic,
            embeddingTarget: embeddingTarget,
            requireAllVolumes: requireAllVolumes
        )
        guard !firstPass.missingVolumeIDs.isEmpty else {
            return firstPass.evidence
        }
        let reloadedList = await reloadMissing(firstPass.missingVolumeIDs)
        if requireAllVolumes && Set(reloadedList.map(\.id)) != Set(firstPass.missingVolumeIDs) {
            throw BookImportError.unavailable
        }
        guard !reloadedList.isEmpty else {
            return firstPass.evidence
        }
        let missedSet = Set(firstPass.missingVolumeIDs)
        let reloadedByID = Dictionary(uniqueKeysWithValues: reloadedList.map { ($0.id, $0) })
        let mergedSnapshots = initialSnapshots.map { doc in
            missedSet.contains(doc.id) ? (reloadedByID[doc.id] ?? doc) : doc
        }
        let retry = try await retrieveCheckingCache(
            from: mergedSnapshots,
            query: query,
            maxPassages: maxPassages,
            chapterLimits: chapterLimits,
            semantic: semantic,
            embeddingTarget: embeddingTarget,
            requireAllVolumes: requireAllVolumes
        )
        if requireAllVolumes && !retry.missingVolumeIDs.isEmpty { throw BookImportError.unavailable }
        return retry.evidence
    }

    /// Returns both the retrieved evidence and any volume IDs whose chunks were evicted between
    /// `snapshots(skipCachedIn:)` and actor execution so callers can retry those specific volumes.
    func retrieveCheckingCache(
        from documents: [KnowledgeDocumentSnapshot],
        query: String,
        maxPassages: Int = 5,
        chapterLimits: [UUID: Int] = [:],
        semantic: Bool = false,
        embeddingTarget: ResolvedEmbeddingTarget? = nil,
        requireAllVolumes: Bool = false
    ) async throws -> (evidence: KnowledgeEvidence, missingVolumeIDs: [UUID]) {
        try Task.checkCancellation()
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxPassages > 0, !documents.isEmpty, cleanQuery.contains(where: { $0.isLetter || $0.isNumber }) else {
            return (KnowledgeEvidence(query: cleanQuery, passages: []), [])
        }

        // 1. Hydrate/chunk all requested volumes and persist into SQLite FTS5.
        let hydrated = try await resolveChunks(for: documents, chapterLimits: chapterLimits, requireAllVolumes: requireAllVolumes)
        guard !hydrated.allChunks.isEmpty else {
            return (KnowledgeEvidence(query: cleanQuery, passages: []), hydrated.missingIDs)
        }

        let allChunks = hydrated.allChunks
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
        let lexicalIDs = hydrated.requiresMemorySearch
            ? Self.inMemoryLexicalCandidateIDs(allChunks: allChunks, searchText: searchText, limit: 60)
            : await fetchLexicalCandidateIDs(
            activeVolumeIDs: hydrated.activeVolumeIDs,
            allChunks: allChunks,
            searchText: searchText,
            chapterLimits: chapterLimits,
            maxPassages: maxPassages
        )
        // Only lexical hits can receive a positive score without a semantic channel.
        // Keep their manuscript order for the ranker's tie breaking.
        let candidates: [KnowledgeChunk]
        if semantic {
            candidates = allChunks
        } else {
            let hitIDs = Set(lexicalIDs)
            candidates = hitIDs.isEmpty ? [] : allChunks.filter { hitIDs.contains($0.chunkID) }
        }
        let chunkByID = Dictionary(candidates.lazy.map { ($0.chunkID, $0) }, uniquingKeysWith: { first, _ in first })
        var scoresByID = KnowledgeRanker.scoreLexical(
            lexicalIDs: lexicalIDs,
            chunkByID: chunkByID,
            phrase: phrase
        )

        // 4. Channel B (optional): Semantic vector retrieval (BYOK with on-device NLEmbedding fallback).
        if semantic {
            if let embeddingTarget, let byokHits = try await byokRetriever.retrieveHits(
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
            chunks: candidates,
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
        return try await runtime.retrieveWithCacheRetry(
            initialSnapshots: initialSnapshots, query: query, maxPassages: maxPassages, chapterLimits: chapterLimits
        ) { @MainActor missingIDs in
            snapshots(for: missingIDs, in: context)
        }
    }

    // MARK: - Internal Hydration & Lexical Helpers

    struct DocumentReadFailure: Error {
        let title: String
        let reason: String
    }

    private struct ResolvedChunks {
        var allChunks: [KnowledgeChunk] = []
        var missingIDs: [UUID] = []
        var activeVolumeIDs: [UUID] = []
        var requiresMemorySearch = false
    }

    private func resolveChunks(
        for documents: [KnowledgeDocumentSnapshot],
        chapterLimits: [UUID: Int],
        requireAllVolumes: Bool
    ) async throws -> ResolvedChunks {
        var resolved = ResolvedChunks()
        var seenDocIDs = Set<UUID>()

        for doc in documents where seenDocIDs.insert(doc.id).inserted {
            try Task.checkCancellation()
            let chunks: [KnowledgeChunk]
            let startEpoch = cache.captureEpoch(for: doc.id)

            do {
                if requireAllVolumes, doc.manifest?.isEmpty == true { throw BookImportError.invalidBook }
                if let cached = cache.chunks(for: doc.id) {
                    chunks = cached
                } else if doc.manuscript == nil, doc.manifest == nil {
                    if let manifest = cache.manifest(for: doc.id),
                       cache.isVolumeEpochCurrent(startEpoch, for: doc.id),
                       let storedMeta = try? await storage.fetchRAGChunkMetadata(volumeIDs: [doc.id]),
                       !storedMeta.isEmpty {
                        let restored = try restoreIndexedChunks(storedMeta, manifest: manifest)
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
                } else {
                    let built = try await ensurePersistedChunks(for: doc, epoch: startEpoch)
                    if built.persisted {
                        cache.store(built.chunks, for: doc.id, ifCurrent: startEpoch)
                    } else {
                        // Do not advertise a cache hit. The next snapshot must retry indexing this document.
                        resolved.requiresMemorySearch = true
                    }
                    chunks = built.chunks
                }
            } catch {
                guard requireAllVolumes, !Task.isCancelled else { throw error }
                throw DocumentReadFailure(title: doc.title, reason: error.localizedDescription)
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
        allChunks: [KnowledgeChunk],
        searchText: String,
        chapterLimits: [UUID: Int],
        maxPassages: Int
    ) async -> [String] {
        do {
            let strictLexical = try await storage.searchRAGLexical(
                volumeIDs: activeVolumeIDs,
                query: searchText,
                chapterLimits: chapterLimits,
                useOR: false,
                limit: 60
            )
            var lexicalIDs = strictLexical.map(\.chunkID)
            var seenLexical = Set(lexicalIDs)

            if lexicalIDs.count < 15 || lexicalIDs.count / 3 < maxPassages {
                let relaxedLexical = try await storage.searchRAGLexical(
                    volumeIDs: activeVolumeIDs,
                    query: searchText,
                    chapterLimits: chapterLimits,
                    useOR: true,
                    limit: 60
                )
                for item in relaxedLexical where seenLexical.insert(item.chunkID).inserted {
                    lexicalIDs.append(item.chunkID)
                }
            }
            return lexicalIDs
        } catch {
            FugueLog.persistence.error("RAG SQLite lexical query failed; falling back to in-memory lexical matching (code \((error as NSError).code))")
            return Self.inMemoryLexicalCandidateIDs(allChunks: allChunks, searchText: searchText, limit: 60)
        }
    }

    private static func inMemoryLexicalCandidateIDs(
        allChunks: [KnowledgeChunk],
        searchText: String,
        limit: Int
    ) -> [String] {
        let terms = Array(PersonaMaterials.terms(in: searchText).prefix(24))
        guard !terms.isEmpty else { return [] }
        var strict: [(chunkID: String, score: Int, order: Int)] = []
        var relaxed: [(chunkID: String, score: Int, order: Int)] = []
        for (order, chunk) in allChunks.enumerated() {
            let body = chunk.text
            let heading = chunk.sectionTitle
            var matched = 0
            var score = 0
            for term in terms {
                let inBody = body.localizedStandardContains(term)
                let inHeading = heading.localizedStandardContains(term)
                if inBody || inHeading {
                    matched += 1
                    score += (inBody ? 2 : 0) + (inHeading ? 1 : 0)
                }
            }
            guard matched > 0 else { continue }
            if matched == terms.count {
                strict.append((chunk.chunkID, score, order))
            } else {
                relaxed.append((chunk.chunkID, score, order))
            }
        }
        strict.sort { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        relaxed.sort { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        return Array((strict + relaxed).prefix(limit).map(\.chunkID))
    }

    private func loadChapters(for doc: KnowledgeDocumentSnapshot, epoch: KnowledgeChunkCache.EpochToken) throws -> [BookChapter] {
        if let manifest = doc.manifest, !manifest.isEmpty {
            let chapters = try BookReadingPage.chapters(from: manifest, through: nil, in: casStore)
            cache.setManifest(manifest, for: doc.id, ifCurrent: epoch)
            return chapters
        }
        if let manuscript = doc.manuscript, !manuscript.isEmpty {
            let decoded = (try? JSONDecoder().decode([BookChapter].self, from: manuscript)) ?? []
            if !decoded.isEmpty, let manifest = try? BookChapterCASHelper.shardChapters(decoded, into: casStore) {
                cache.setManifest(manifest, for: doc.id, ifCurrent: epoch)
            }
            return decoded
        }
        return []
    }

    private func restoreIndexedChunks(_ metadata: [RAGLexicalCandidate], manifest: [BookChapterMeta]) throws -> [KnowledgeChunk] {
        guard !manifest.isEmpty else { throw BookImportError.invalidBook }
        return try KnowledgeChunker.restoreChunks(from: metadata, chapterCount: manifest.count) { index in
            guard let text = casStore.loadText(forDigest: manifest[index].blobDigest) else {
                throw BookImportError.invalidBook
            }
            return text
        }
    }

    private func ensurePersistedChunks(for doc: KnowledgeDocumentSnapshot, epoch: KnowledgeChunkCache.EpochToken) async throws -> (chunks: [KnowledgeChunk], persisted: Bool) {
        let contentHash = KnowledgeChunker.contentHash(for: doc)
        if (try? await storage.isRAGVolumeUpToDate(volumeID: doc.id, contentHash: contentHash)) == true,
           let stored = try? await storage.fetchRAGChunkMetadata(volumeIDs: [doc.id]), !stored.isEmpty {
            if let manifest = doc.manifest, !manifest.isEmpty {
                let chunks = try restoreIndexedChunks(stored, manifest: manifest)
                cache.setManifest(manifest, for: doc.id, ifCurrent: epoch)
                return (chunks, true)
            }
            let chapters = try loadChapters(for: doc, epoch: epoch)
            return (KnowledgeChunker.restoreChunks(from: stored, chapterCount: chapters.count) { chapters[$0].text }, true)
        }

        let chapters = try loadChapters(for: doc, epoch: epoch)
        let built = KnowledgeChunker.buildChunks(volumeID: doc.id, documentTitle: doc.title, chapters: chapters)
        let toStore = KnowledgeChunker.toStoredChunks(built)
        do {
            try await storage.storeRAGVolume(volumeID: doc.id, title: doc.title, contentHash: contentHash, chunks: toStore)
            return (built, true)
        } catch {
            try Task.checkCancellation()
            FugueLog.persistence.error("RAG indexing failed, using in-memory search (code \((error as NSError).code))")
            return (built, false)
        }
    }
}
