import Foundation
import FugueCore
import SwiftData

extension BackupImportCoordinator {
    private static func recordManualRestore(_ kind: SyncEntityKind, id: UUID, enforcingTombstones: Bool,
                                          into sidecars: inout BackupPostCommitSidecarUpdates) {
        if !enforcingTombstones { sidecars.manuallyRestoredItems.append((kind, id)) }
    }

    static func importAnnotationsAndBooks(
        archive: BackupArchive,
        enforcingTombstones: Bool,
        mergedTombstones: [SyncTombstoneKey: Date],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        chapterCounts: inout [UUID: Int],
        importBlobStore: CASBlobStore,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        let annotations = archive.annotations ?? []
        if !annotations.isEmpty || mergedTombstones.keys.contains(where: { $0.kind == .readingAnnotation }) {
            var saved = Dictionary(uniqueKeysWithValues: try txContext.fetch(FetchDescriptor<ReadingAnnotation>()).map { ($0.id, $0) })
            for (id, item) in saved where isBlockedByTombstone(.readingAnnotation, id, item.updatedAt) {
                saved.removeValue(forKey: id)
                txContext.delete(item)
                sidecars.deletedSyncEntities.insert(.init(kind: .readingAnnotation, id: id))
                summary.deleted += 1
            }
            for item in annotations {
                if isBlockedByTombstone(.readingAnnotation, item.id, item.effectiveUpdatedAt) { continue }
                if let local = saved[item.id] {
                    guard enforcingTombstones && item.effectiveUpdatedAt > local.updatedAt else { continue }
                    local.apply(item)
                } else {
                    txContext.insert(ReadingAnnotation(item))
                }
                recordManualRestore(.readingAnnotation, id: item.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
                summary.annotations += 1
            }
        }

        for book in archive.books ?? [] {
            if isBlockedByTombstone(.book, book.id, book.importedAt) { continue }
            let prepared = try book.validatedManuscript(casStore: importBlobStore)
            if book.originalPDFDigest != nil || book.originalPDFData != nil {
                let bytes = book.originalPDFData ?? book.originalPDFDigest.flatMap {
                    importBlobStore.loadData(forDigest: $0, maximumBytes: BookImporter.maximumFileBytes)
                }
                guard let bytes, bytes.count <= BookImporter.maximumFileBytes,
                      UUID(contentOf: bytes) == book.id,
                      bytes.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else {
                    throw BackupError.unrecognizedFormat
                }
                if let digest = book.originalPDFDigest {
                    guard CASBlobStore.sha256Hex(of: bytes) == digest else { throw BackupError.unrecognizedFormat }
                    sidecars.originalPDFs[book.id] = digest
                } else {
                    sidecars.originalPDFs[book.id] = try importBlobStore.storeData(bytes)
                }
            }
            let bookIDToInsert: UUID?
            if let local = try BookLibrary.find(book.id, in: txContext) {
                sidecars.deletedBookIDs.removeAll { $0 == local.id }
                sidecars.deletedSyncEntities.remove(.init(kind: .book, id: local.id))
                // validatedManuscript permits a different fingerprint only for ordered PDF pages.
                // Keep the stable citation ID during sync, including replay of stale snapshots.
                if enforcingTombstones || prepared.id == local.id, book.importedAt > local.importedAt {
                    local.title = book.title
                    local.chapterManifest = prepared.chapterManifest
                    local.manuscriptByteCount = prepared.data.count
                    local.importedAt = book.importedAt
                    sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                    chapterCounts[local.id] = prepared.chapterTitles.count
                    summary.books += 1
                    recordManualRestore(.book, id: local.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
                    bookIDToInsert = nil
                } else if !enforcingTombstones, prepared.id != local.id, prepared.chapterManifest != local.chapterManifest,
                   try BookLibrary.find(prepared.id, in: txContext) == nil {
                    bookIDToInsert = prepared.id
                } else { bookIDToInsert = nil }
            } else {
                bookIDToInsert = book.id
            }
            if let insertID = bookIDToInsert {
                txContext.insert(BookVolume(id: insertID, title: book.title, chapterManifest: prepared.chapterManifest,
                                            byteCount: prepared.data.count, importedAt: book.importedAt))
                sidecars.deletedBookIDs.removeAll { $0 == insertID || $0 == book.id }
                sidecars.deletedSyncEntities.remove(.init(kind: .book, id: insertID))
                sidecars.deletedSyncEntities.remove(.init(kind: .book, id: book.id))
                sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                chapterCounts[insertID] = prepared.chapterTitles.count
                summary.books += 1
                recordManualRestore(.book, id: insertID, enforcingTombstones: enforcingTombstones, into: &sidecars)
            }
        }
    }

    static func importProfilesAndShelfPositions(
        archive: BackupArchive,
        enforcingTombstones: Bool,
        profileBase: SyncProfileBaseline?,
        existingConversations: [UUID: Conversation],
        checkedProgress: (BookFriend?) -> BookFriend?,
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws -> [UUID: GroupMember] {
        let profiles = archive.personaProfiles ?? []
        let positions = archive.shelfPositions ?? []
        guard Set(profiles.map(\.id)).count == profiles.count,
              Set(positions.map(\.bookID)).count == positions.count else {
            throw BackupError.conflictingIDs
        }
        var linkedProfiles: [UUID: GroupMember] = [:]
        var updatedProfileIDs = Set<UUID>()
        if !profiles.isEmpty || archive.conversations.contains(where: { chat in
            chat.assistanceSettings?.privatePersona?.profileID != nil ||
                chat.assistanceSettings?.groupMembers.contains { $0.profileID != nil } == true
        }) {
            var savedProfilesByID: [UUID: PersonaProfile] = [:]
            for saved in try txContext.fetch(FetchDescriptor<PersonaProfile>()) {
                savedProfilesByID[saved.id] = saved
                linkedProfiles[saved.id] = try saved.member()
            }
            for var member in profiles {
                guard member.profileID == member.id, !member.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BackupError.unrecognizedFormat
                }
                if isBlockedByTombstone(.personaProfile, member.id, nil) { continue }
                member.bookFriend = checkedProgress(member.bookFriend)
                var portable = member.portableProfile
                if let local = linkedProfiles[member.id] {
                    portable = portable.preservingRedactedFeedAddresses(from: local)
                }
                if let existingSaved = savedProfilesByID[member.id] {
                    guard enforcingTombstones, let local = linkedProfiles[member.id]?.portableProfile, local != portable else { continue }
                    if let merged = try SyncProfileBaseline.merged(local, incoming: portable, base: profileBase?.people[member.id]) {
                        if merged != portable { summary.keptLocalProfileChanges = true }
                        if merged != local {
                            existingSaved.name = merged.name
                            existingSaved.memberData = try JSONEncoder().encode(merged)
                            linkedProfiles[member.id] = merged
                            updatedProfileIDs.insert(member.id)
                            summary.restoredProfiles += 1
                        }
                        continue
                    }
                    let copyID = try SyncProfileBaseline.conflictID(for: portable)
                    summary.keptLocalProfileChanges = true
                    guard savedProfilesByID[copyID] == nil, !isBlockedByTombstone(.personaProfile, copyID, nil) else { continue }
                    portable.id = copyID
                    portable.profileID = copyID
                    portable.name = String(localized: "\(portable.name)（同步副本）")
                    summary.profileConflictCopies += 1
                }
                let saved = try PersonaProfile(portable)
                txContext.insert(saved)
                savedProfilesByID[saved.id] = saved
                linkedProfiles[saved.id] = portable
                updatedProfileIDs.insert(saved.id)
                summary.restoredProfiles += 1
                recordManualRestore(.personaProfile, id: member.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
            }
        }
        if !updatedProfileIDs.isEmpty {
            for (_, localConv) in existingConversations {
                var settings = localConv.assistanceSettings
                var touched = false
                for i in settings.groupMembers.indices {
                    let member = settings.groupMembers[i]
                    if let pid = member.profileID, updatedProfileIDs.contains(pid), let updated = linkedProfiles[pid] {
                        var merged = updated.inRoom(replacing: member)
                        merged.target = member.target
                        merged.bookFriend = member.bookFriend
                        settings.groupMembers[i] = merged
                        touched = true
                    }
                }
                if let old = settings.privatePersona, let pid = old.profileID, updatedProfileIDs.contains(pid), let updated = linkedProfiles[pid] {
                    var mergedPersona = updated.preservingRedactedFeedAddresses(from: old)
                    mergedPersona.target = old.target
                    mergedPersona.bookFriend = old.bookFriend
                    settings.privatePersona = mergedPersona
                    if localConv.title == old.name { localConv.title = updated.name }
                    localConv.assistantEmoji = updated.avatarEmoji
                    touched = true
                }
                if touched { localConv.assistanceSettings = settings }
            }
        }
        for point in positions {
            guard let book = try BookLibrary.find(point.bookID, in: txContext),
                  book.chapterTitles.indices.contains(point.chapter), point.paragraph >= 0 else { continue }
            let existing = try ShelfReadingState.find(point.bookID, in: txContext)
            if let existing {
                guard enforcingTombstones, let timestamp = point.updatedTimestamp,
                      timestamp > (existing.updatedTimestamp ?? 0) else { continue }
            }
            let state = existing ?? ShelfReadingState(bookID: point.bookID)
            state.conversationID = point.conversationID
            state.chapter = point.chapter
            state.paragraph = point.paragraph
            state.updatedTimestamp = point.updatedTimestamp
            if existing == nil { txContext.insert(state) }
        }
        return linkedProfiles
    }

    static func importRequestsAndMemories(
        incomingRequests: [RequestRecord.Snapshot],
        incomingMemories: [PersonalMemory.Snapshot],
        enforcingTombstones: Bool,
        recordsByID: inout [UUID: RequestRecord],
        existingMemories: inout Set<UUID>,
        memoriesByID: [UUID: PersonalMemory],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        for snapshot in incomingRequests {
            if let local = recordsByID[snapshot.id] {
                if try RequestLedger.mergeMissingPrices(from: snapshot, into: local, in: txContext, supplemental: &sidecars.cachePrices) {
                    summary.requests += 1
                }
                continue
            }
            let record = RequestRecord(snapshot: snapshot, persistCachePrices: false)
            txContext.insert(record)
            if record.kind.usesAudioPricing, let meter = snapshot.practiceMeter {
                try PracticeMeterRecord.restoreMeter(meter, for: record.id, in: txContext)
            }
            recordsByID[record.id] = record
            if let pair = snapshot.cachePricePair {
                sidecars.cachePrices[snapshot.id] = pair
            }
            summary.requests += 1
        }

        for mem in incomingMemories {
            if isBlockedByTombstone(.memory, mem.id, mem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? mem.createdAt) { continue }
            if existingMemories.contains(mem.id), let local = memoriesByID[mem.id] {
                guard enforcingTombstones, let timestamp = mem.updatedTimestamp,
                      timestamp > (local.updatedTimestamp ?? 0) else { continue }
                local.content = mem.content
                local.isEnabled = mem.isEnabled
                local.updatedTimestamp = timestamp
                continue
            }
            guard existingMemories.count < PersonalMemory.maximumMergedCount else { throw BackupError.personalMemoryLimit }
            let memory = PersonalMemory(
                id: mem.id,
                content: mem.content,
                isEnabled: mem.isEnabled,
                createdAt: mem.createdAt
            )
            memory.updatedTimestamp = mem.updatedTimestamp
            txContext.insert(memory)
            existingMemories.insert(mem.id)
            summary.memories += 1
            recordManualRestore(.memory, id: mem.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
        }
        sidecars.survivingMemoryIDs = existingMemories
        sidecars.deletedMemoryIDs.removeAll { existingMemories.contains($0) }
    }

    static func importProvidersAndPresets(
        archive: BackupArchive,
        localProviders: [ProviderConfig],
        localPresets: [AssistantPreset],
        existingProviders: inout Set<UUID>,
        existingPresets: inout Set<UUID>,
        enforcingTombstones: Bool,
        profileBase: SyncProfileBaseline?,
        localBindings: [String: [UUID]],
        providersAwaitingCredentials: Set<UUID>,
        profileScope: String,
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        let localProvidersByID = Dictionary(uniqueKeysWithValues: localProviders.filter { existingProviders.contains($0.id) }.map { ($0.id, $0) })
        let localPresetsByID = Dictionary(uniqueKeysWithValues: localPresets.filter { existingPresets.contains($0.id) }.map { ($0.id, $0) })

        for p in archive.providers {
            if isBlockedByTombstone(.provider, p.id, p.updatedAt) { continue }
            if existingProviders.contains(p.id) {
                if let local = localProvidersByID[p.id],
                   BackupEntityMergers.mergeExistingProvider(p, into: local, enforcingTombstones: enforcingTombstones) {
                    summary.providers += 1
                } else {
                    summary.skipped += 1
                }
                continue
            }
            let provider = ProviderConfig(
                id: p.id, name: p.name,
                protocolType: APIProtocolType(rawValue: p.protocolRaw) ?? .openAICompatible,
                baseURL: p.baseURL, iconSymbol: p.iconSymbol, accentHex: p.accentHex,
                isEnabled: false,
                sortOrder: p.sortOrder, models: p.models,
                customHeaders: p.customHeaders.map(BackupArchiveValidator.portableHeader), notes: p.notes, isRestored: true
            )
            if p.protocolRaw == ChatGPTPlan.protocolMarker { provider.setProtocolRaw(ChatGPTPlan.protocolMarker) }
            if let incomingUpdated = p.updatedAt { provider.updatedAt = incomingUpdated }
            txContext.insert(provider)
            if enforcingTombstones, p.isEnabled, providersAwaitingCredentials.contains(p.id) {
                txContext.insert(PendingProviderActivation(provider: provider, profileScope: profileScope))
            }
            existingProviders.insert(p.id)
            summary.providers += 1
            recordManualRestore(.provider, id: p.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
        }

        for var p in archive.presets {
            p.thinkingBudgetTokens = min(max(0, p.thinkingBudgetTokens), 32768)
            if isBlockedByTombstone(.preset, p.id, nil) { continue }
            if existingPresets.contains(p.id) {
                guard enforcingTombstones, let local = localPresetsByID[p.id] else { summary.skipped += 1; continue }
                let current = BackupExportBuilder.presetSnapshot(local, bindings: localBindings)
                guard current != p else { summary.skipped += 1; continue }
                if let merged = try SyncProfileBaseline.merged(current, incoming: p, base: profileBase?.presets[p.id]) {
                    if merged != p { summary.keptLocalProfileChanges = true }
                    var presetChanged = BackupEntityMergers.mergeExistingPreset(merged, into: local)
                    if merged.knowledgeVolumeIDs != current.knowledgeVolumeIDs || merged.memoryIDs != current.memoryIDs {
                        sidecars.updatedPresetKnowledgeBindings[p.id] = merged.knowledgeVolumeIDs ?? []
                        sidecars.updatedPresetMemoryBindings[p.id] = merged.memoryIDs.map(Set.init)
                        presetChanged = true
                    }
                    if presetChanged { summary.presets += 1 } else { summary.skipped += 1 }
                    continue
                }
                let copyID = try SyncProfileBaseline.conflictID(for: p)
                summary.keptLocalProfileChanges = true
                guard !existingPresets.contains(copyID), !isBlockedByTombstone(.preset, copyID, nil) else { continue }
                p.id = copyID
                p.isBuiltIn = false
                p.name = String(localized: "\(p.name)（同步副本）")
                summary.profileConflictCopies += 1
            }
            sidecars.presetKnowledgeBindings[p.id] = p.knowledgeVolumeIDs ?? []
            sidecars.presetMemoryBindings[p.id] = p.memoryIDs
            txContext.insert(AssistantPreset(
                id: p.id, name: p.name, iconEmoji: p.iconEmoji, subtitle: p.subtitle,
                systemPrompt: p.systemPrompt, temperature: p.temperature,
                useCustomTemperature: p.useCustomTemperature, topP: p.topP,
                maxOutputTokens: p.maxOutputTokens, contextMessageLimit: p.contextMessageLimit,
                enableThinking: p.enableThinking, thinkingBudgetTokens: p.thinkingBudgetTokens,
                isBuiltIn: p.isBuiltIn, sortOrder: p.sortOrder
            ))
            existingPresets.insert(p.id)
            summary.presets += 1
            recordManualRestore(.preset, id: p.id, enforcingTombstones: enforcingTombstones, into: &sidecars)
        }
    }
}
