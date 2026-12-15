import Foundation
import os
import FuguePersistence

/// Thread-safe membership set allowing `@MainActor` snapshot builders to skip faulting warm volumes
/// without hopping onto `KnowledgeRuntime`.
final class KnowledgeCachedVolumeSet: Sendable {
    private let ids = OSAllocatedUnfairLock(initialState: Set<UUID>())

    func contains(_ volumeID: UUID) -> Bool {
        ids.withLock { $0.contains(volumeID) }
    }

    func insert(_ volumeID: UUID) {
        ids.withLock { _ = $0.insert(volumeID) }
    }

    func remove(_ volumeID: UUID) {
        ids.withLock { _ = $0.remove(volumeID) }
    }

    func removeAll() {
        ids.withLock { $0.removeAll() }
    }
}

/// Byte-budgeted LRU chunk cache with epoch invalidation guards to prevent stale async hydrations
/// from repopulating an evicted or invalidated volume.
///
/// Not thread-safe on its own; owned exclusively by `actor KnowledgeRuntime`.
final class KnowledgeChunkCache {
    static let maxCachedVolumes = 8
    static let defaultMaxCachedTextBytes = 24 * 1024 * 1024

    struct EpochToken: Equatable, Sendable {
        let global: UInt64
        let volume: UInt64
    }

    private let maxCachedTextBytes: Int
    private let cachedVolumeIDs: KnowledgeCachedVolumeSet
    private var chunkCache: [UUID: [KnowledgeChunk]] = [:]
    private var volumeManifests: [UUID: [BookChapterMeta]] = [:]
    private var cacheOrder: [UUID] = []
    private var cachedByteCountByVolume: [UUID: Int] = [:]
    private(set) var totalCachedBytes = 0
    private var invalidationEpoch: UInt64 = 0
    private var volumeEpochs: [UUID: UInt64] = [:]

    init(
        maxCachedTextBytes: Int = KnowledgeChunkCache.defaultMaxCachedTextBytes,
        cachedVolumeIDs: KnowledgeCachedVolumeSet = KnowledgeCachedVolumeSet()
    ) {
        self.maxCachedTextBytes = max(1, maxCachedTextBytes)
        self.cachedVolumeIDs = cachedVolumeIDs
    }

    var cachedVolumeCount: Int { chunkCache.count }

    func isCached(_ volumeID: UUID) -> Bool {
        cachedVolumeIDs.contains(volumeID)
    }

    func captureEpoch(for volumeID: UUID) -> EpochToken {
        EpochToken(global: invalidationEpoch, volume: volumeEpochs[volumeID, default: 0])
    }

    func isVolumeEpochCurrent(_ token: EpochToken, for volumeID: UUID) -> Bool {
        volumeEpochs[volumeID, default: 0] == token.volume
    }

    func isFullEpochCurrent(_ token: EpochToken, for volumeID: UUID) -> Bool {
        invalidationEpoch == token.global && volumeEpochs[volumeID, default: 0] == token.volume
    }

    func chunks(for volumeID: UUID) -> [KnowledgeChunk]? {
        guard let cached = chunkCache[volumeID] else { return nil }
        touchCacheKey(volumeID)
        return cached
    }

    func manifest(for volumeID: UUID) -> [BookChapterMeta]? {
        volumeManifests[volumeID]
    }

    func setManifest(_ manifest: [BookChapterMeta], for volumeID: UUID, ifCurrent epoch: EpochToken) {
        guard isVolumeEpochCurrent(epoch, for: volumeID) else { return }
        volumeManifests[volumeID] = manifest
    }

    func store(_ chunks: [KnowledgeChunk], for volumeID: UUID, ifCurrent token: EpochToken? = nil) {
        if let token, !isFullEpochCurrent(token, for: volumeID) {
            return
        }
        let byteCost = chunks.reduce(0) { $0 + $1.text.utf8.count + $1.sectionTitle.utf8.count }
        if let previousBytes = cachedByteCountByVolume[volumeID] {
            totalCachedBytes = max(0, totalCachedBytes - previousBytes)
        }
        chunkCache[volumeID] = chunks
        cachedByteCountByVolume[volumeID] = byteCost
        totalCachedBytes += byteCost
        touchCacheKey(volumeID)
        cachedVolumeIDs.insert(volumeID)
        while cacheOrder.count > Self.maxCachedVolumes
                || (cacheOrder.count > 1 && totalCachedBytes > maxCachedTextBytes) {
            let evicted = cacheOrder.removeFirst()
            chunkCache.removeValue(forKey: evicted)
            if let evictedBytes = cachedByteCountByVolume.removeValue(forKey: evicted) {
                totalCachedBytes = max(0, totalCachedBytes - evictedBytes)
            }
            cachedVolumeIDs.remove(evicted)
        }
    }

    func invalidate(volumeID: UUID) {
        invalidationEpoch &+= 1
        volumeEpochs[volumeID, default: 0] &+= 1
        chunkCache.removeValue(forKey: volumeID)
        volumeManifests.removeValue(forKey: volumeID)
        cacheOrder.removeAll { $0 == volumeID }
        if let removedBytes = cachedByteCountByVolume.removeValue(forKey: volumeID) {
            totalCachedBytes = max(0, totalCachedBytes - removedBytes)
        }
        cachedVolumeIDs.remove(volumeID)
    }

    func evictAll() {
        invalidationEpoch &+= 1
        chunkCache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        cachedByteCountByVolume.removeAll(keepingCapacity: false)
        totalCachedBytes = 0
        cachedVolumeIDs.removeAll()
    }

    private func touchCacheKey(_ volumeID: UUID) {
        if let idx = cacheOrder.firstIndex(of: volumeID) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(volumeID)
    }
}
