import Foundation
import FugueCore
import SwiftData


extension BackupService {
    @MainActor
    static func importData(
        _ backup: DecodedBackup,
        in txContext: ModelContext,
        sidecars: inout PostCommitSidecarUpdates,
        tombstonePolicy: SyncTombstonePolicy,
        profileBase: SyncProfileBaseline?,
        localBindings: [String: [UUID]],
        importBlobStore: CASBlobStore,
        providersAwaitingCredentials: Set<UUID>,
        profileScope: String
    ) throws -> ImportSummary {
        var summary = ImportSummary()

        switch backup {
        case .full(let archive):
            guard archive.formatVersion <= BackupArchive.currentFormatVersion else { throw BackupError.newerFormat(archive.formatVersion) }
            let localProviders = try txContext.fetch(FetchDescriptor<ProviderConfig>())
            let localPresets = try txContext.fetch(FetchDescriptor<AssistantPreset>())
            var existingConversations = Dictionary(uniqueKeysWithValues:
                try txContext.fetch(FetchDescriptor<Conversation>()).map { ($0.id, $0) })
            let existingRequestList = try txContext.fetch(FetchDescriptor<RequestRecord>())
            var recordsByID = Dictionary(uniqueKeysWithValues: existingRequestList.map { ($0.id, $0) })
            let localMemories = try txContext.fetch(FetchDescriptor<PersonalMemory>())

            var mergedTombstones: [SyncTombstoneKey: Date] = [:]
            let enforcingTombstones: Bool
            if case .enforce(let store) = tombstonePolicy {
                enforcingTombstones = true
                mergedTombstones = try store.readableMap()
                let cutoff = Date().addingTimeInterval(-SyncTombstoneStore.retentionInterval)
                let incoming = (archive.tombstones ?? []).filter { $0.kind.retainsDeletion(at: $0.deletedAt, cutoff: cutoff) }
                sidecars.incomingTombstones = incoming
                for mark in incoming {
                    if let existing = mergedTombstones[mark.key], existing >= mark.deletedAt { continue }
                    mergedTombstones[mark.key] = mark.deletedAt
                }
                sidecars.mergedTombstoneMap = mergedTombstones
            } else {
                enforcingTombstones = false
            }

            func isBlockedByTombstone(kind: SyncEntityKind, id: UUID, timestamp: Date?) -> Bool {
                guard enforcingTombstones,
                      let deletedAt = mergedTombstones[SyncTombstoneKey(kind: kind, id: id)] else {
                    return false
                }
                if let timestamp, timestamp > deletedAt {
                    sidecars.clearedTombstones.append(SyncTombstoneKey(kind: kind, id: id))
                    return false
                }
                return true
            }

            func unique(_ ids: [UUID]) -> Bool { Set(ids).count == ids.count }
            guard archive.conversations.allSatisfy({ $0.messages.count <= maximumImportedMessagesPerConversation }) else {
                throw BackupError.conversationMessageLimit
            }
            let incomingMessages = archive.conversations.flatMap(\.messages)
            var remainingRevisionBudget = maximumArchiveRevisions
            for message in incomingMessages {
                try countRevisions(in: message, remaining: &remainingRevisionBudget)
                guard MessageAttachment.encodedPayloadSize(message.attachments, in: importBlobStore) != nil else {
                    throw AttachmentError.limit
                }
                if let meta = message.assistanceMetadata {
                    guard meta.revisions.allSatisfy({ MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }),
                          (meta.arenaDecisions ?? []).allSatisfy({ decision in
                              decision.answers.allSatisfy { MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }
                          }) else { throw AttachmentError.limit }
                }
            }
            let incomingRequests = archive.requests ?? []
            let latestByMessage = Dictionary(grouping: incomingRequests, by: \.messageID)
                .compactMapValues { $0.max(by: { $0.attempt < $1.attempt })?.id }
            let incomingMemories = archive.memories ?? []
            let incomingBooks = archive.books ?? []
            if let learning = archive.englishCoach {
                guard learning.memory.weakWords.count <= 50, learning.memory.grammarBlindspots.count <= 40,
                      learning.memory.seenChunks.count <= 120, learning.recentTopicTitles.count <= 20 else {
                    throw BackupError.unrecognizedFormat
                }
            }
            for record in (archive.friendMemories?.records ?? [:]).values {
                let range = 0..<BookManuscript.maximumChapters
                guard record.entries.count <= FriendMemoryStore.maximumEntriesPerFriend,
                      record.summaryThroughChapter.map(range.contains) != false,
                      record.entries.allSatisfy({ $0.throughChapter.map(range.contains) != false }) else {
                    throw BackupError.unrecognizedFormat
                }
            }
            let collections = archive.memoryCollections ?? []
            guard unique(collections.map(\.id)), collections.allSatisfy(\.isValid) else { throw BackupError.unrecognizedFormat }
            let annotations = archive.annotations ?? []
            guard unique(annotations.map(\.id)), annotations.allSatisfy(\.isValid) else { throw BackupError.unrecognizedFormat }
            let blindCases = archive.blindCases ?? []
            guard blindCases.count <= BlindLibrary.maximumCases,
                  unique(blindCases.map(\.id)),
                  blindCases.allSatisfy({ $0.rounds.count <= BlindLibrary.maximumRoundsPerCase && MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }) else {
                throw BackupError.unrecognizedFormat
            }
            let capabilityProbes = archive.capabilityProbes ?? []
            guard capabilityProbes.count <= CapabilityProbe.maximumExportedProbes,
                  capabilityProbes.allSatisfy(\.isValid) else {
                throw BackupError.unrecognizedFormat
            }
            let incomingMCPServers = archive.mcpServers ?? []
            guard incomingMCPServers.count <= MCPServerStore.maximumServers,
                  unique(incomingMCPServers.map(\.id)) else {
                throw BackupError.unrecognizedFormat
            }

            guard unique(archive.providers.map(\.id)),
                  unique(archive.presets.map(\.id)),
                  unique(archive.conversations.map(\.id)),
                  archive.conversations.allSatisfy({ unique($0.assistanceSettings?.groupMembers.map(\.id) ?? []) }),
                  unique(incomingMessages.map(\.id)),
                  unique(incomingRequests.map(\.id)),
                  unique(incomingMemories.map(\.id)),
                  unique(incomingBooks.map(\.id)) else {
                throw BackupError.conflictingIDs
            }

            // Validate personal memory bounds atomically before mutating anything.
            guard incomingMemories.count <= PersonalMemory.maximumMergedCount else { throw BackupError.personalMemoryLimit }
            for mem in incomingMemories {
                let trimmed = mem.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, mem.content.count <= PersonalMemory.maximumCharacters else {
                    throw BackupError.unrecognizedFormat
                }
            }

            var existingMessages = Dictionary(uniqueKeysWithValues:
                try txContext.fetch(FetchDescriptor<ChatMessage>()).map { ($0.id, $0) })
            for conversation in archive.conversations {
                var groupParents: [UUID: UUID] = [:]
                for msg in existingConversations[conversation.id]?.messages ?? [] {
                    if let group = msg.comparisonGroupID { groupParents[group] = msg.parentMessageID ?? ConversationTree.virtualRootID }
                }
                for incoming in conversation.messages {
                    if let group = incoming.comparisonGroupID {
                        let parent = incoming.parentMessageID ?? ConversationTree.virtualRootID
                        if let existing = groupParents[group], existing != parent { throw BackupError.conflictingIDs }
                        groupParents[group] = parent
                    }
                    if let local = existingMessages[incoming.id], local.conversation?.id != conversation.id {
                        throw BackupError.conflictingIDs
                    }
                }
            }

            // Propagate remote deletions to locally existing entities when syncing.
            var existingProviders = Set(localProviders.map(\.id))
            var existingPresets = Set(localPresets.map(\.id))
            var existingMemories = Set(localMemories.map(\.id))
            let memoriesByID = Dictionary(uniqueKeysWithValues: localMemories.map { ($0.id, $0) })

            if enforcingTombstones && !mergedTombstones.isEmpty {
                for localBook in try txContext.fetch(FetchDescriptor<BookVolume>()) {
                    if isBlockedByTombstone(kind: .book, id: localBook.id, timestamp: localBook.importedAt) {
                        if let state = try ShelfReadingState.find(localBook.id, in: txContext) {
                            txContext.delete(state)
                        }
                        txContext.delete(localBook)
                        sidecars.deletedBookIDs.append(localBook.id)
                        sidecars.deletedSyncEntities.insert(.init(kind: .book, id: localBook.id))
                        summary.deleted += 1
                    }
                }
                for savedProfile in try txContext.fetch(FetchDescriptor<PersonaProfile>()) {
                    if isBlockedByTombstone(kind: .personaProfile, id: savedProfile.id, timestamp: nil) {
                        txContext.delete(savedProfile)
                        sidecars.deletedSyncEntities.insert(.init(kind: .personaProfile, id: savedProfile.id))
                        summary.deleted += 1
                    }
                }
                for localMem in localMemories {
                    if isBlockedByTombstone(kind: .memory, id: localMem.id, timestamp: localMem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? localMem.createdAt) {
                        txContext.delete(localMem)
                        existingMemories.remove(localMem.id)
                        sidecars.deletedMemoryIDs.append(localMem.id)
                        summary.deleted += 1
                    }
                }
                let incomingProviderDates = Dictionary(uniqueKeysWithValues: archive.providers.compactMap { p in p.updatedAt.map { (p.id, $0) } })
                for localProvider in localProviders {
                    if isBlockedByTombstone(kind: .provider, id: localProvider.id, timestamp: max(localProvider.updatedAt, incomingProviderDates[localProvider.id] ?? .distantPast)) {
                        let credID = localProvider.credentialID
                        sidecars.deletedKeychainAccounts.append(credID.uuidString)
                        sidecars.deletedKeychainAccounts.append(KeychainService.extraKeysAccount(providerID: credID))
                        for header in localProvider.customHeaders where header.isSecret {
                            sidecars.deletedKeychainAccounts.append(
                                KeychainService.headerAccount(providerID: credID, headerID: header.id)
                            )
                        }
                        txContext.delete(localProvider)
                        if let activation = try PendingProviderActivation.find(localProvider.id, in: txContext) { txContext.delete(activation) }
                        sidecars.deletedSyncEntities.insert(.init(kind: .provider, id: localProvider.id))
                        existingProviders.remove(localProvider.id)
                        summary.deleted += 1
                    }
                }
                for localPreset in localPresets {
                    if isBlockedByTombstone(kind: .preset, id: localPreset.id, timestamp: nil) {
                        txContext.delete(localPreset)
                        existingPresets.remove(localPreset.id)
                        sidecars.deletedPresetIDs.append(localPreset.id)
                        sidecars.deletedSyncEntities.insert(.init(kind: .preset, id: localPreset.id))
                        summary.deleted += 1
                    }
                }
                let incomingConversationDates = Dictionary(
                    archive.conversations.map { ($0.id, $0.updatedAt) },
                    uniquingKeysWith: { max($0, $1) }
                )
                for (convID, localConv) in existingConversations {
                    let effectiveTimestamp = max(localConv.updatedAt, incomingConversationDates[convID] ?? .distantPast)
                    if isBlockedByTombstone(kind: .conversation, id: convID, timestamp: effectiveTimestamp) {
                        for msg in localConv.messages {
                            existingMessages.removeValue(forKey: msg.id)
                        }
                        txContext.delete(localConv)
                        existingConversations.removeValue(forKey: convID)
                        sidecars.deletedConversationIDs.append(convID)
                        summary.deleted += 1
                    }
                }
            }

            var chapterCounts = try Dictionary(uniqueKeysWithValues:
                txContext.fetch(FetchDescriptor<BookVolume>()).map { ($0.id, $0.chapterTitles.count) })
            if !annotations.isEmpty || mergedTombstones.keys.contains(where: { $0.kind == .readingAnnotation }) {
                var saved = Dictionary(uniqueKeysWithValues: try txContext.fetch(FetchDescriptor<ReadingAnnotation>()).map { ($0.id, $0) })
                for (id, item) in saved where isBlockedByTombstone(kind: .readingAnnotation, id: id, timestamp: item.updatedAt) {
                    saved.removeValue(forKey: id)
                    txContext.delete(item)
                    sidecars.deletedSyncEntities.insert(.init(kind: .readingAnnotation, id: id))
                    summary.deleted += 1
                }
                for item in annotations {
                    if isBlockedByTombstone(kind: .readingAnnotation, id: item.id, timestamp: item.effectiveUpdatedAt) { continue }
                    if let local = saved[item.id] {
                        guard enforcingTombstones && item.effectiveUpdatedAt > local.updatedAt else { continue }
                        local.apply(item)
                    } else {
                        txContext.insert(ReadingAnnotation(item))
                    }
                    if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.readingAnnotation, item.id)) }
                    summary.annotations += 1
                }
            }
            func checkedProgress(_ friend: BookFriend?) -> BookFriend? {
                friend.map { $0.validatingRestoredProgress(chapterCount: chapterCounts[$0.bookID]) }
            }
            for book in incomingBooks {
                let prepared = try book.validatedManuscript(casStore: importBlobStore)
                if isBlockedByTombstone(kind: .book, id: book.id, timestamp: book.importedAt) {
                    continue
                }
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
                if let local = try BookLibrary.find(book.id, in: txContext) {
                    // Imported OCR text cannot establish that new pages came from the local PDF.
                    // Keep the local citation target stable and retain a distinct manuscript by its content ID.
                    if prepared.id != local.id, prepared.chapterManifest != local.chapterManifest,
                       try BookLibrary.find(prepared.id, in: txContext) == nil {
                        txContext.insert(BookVolume(id: prepared.id, title: book.title,
                                                   chapterManifest: prepared.chapterManifest,
                                                   byteCount: prepared.data.count, importedAt: book.importedAt))
                        sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                        chapterCounts[prepared.id] = prepared.chapterTitles.count
                        summary.books += 1
                        if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.book, prepared.id)) }
                    }
                } else {
                    txContext.insert(BookVolume(
                        id: book.id,
                        title: book.title,
                        chapterManifest: prepared.chapterManifest,
                        byteCount: prepared.data.count,
                        importedAt: book.importedAt
                    ))
                    sidecars.restoredBookDigests.formUnion(prepared.chapterManifest.map(\.blobDigest))
                    chapterCounts[book.id] = prepared.chapterTitles.count
                    summary.books += 1
                    if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.book, book.id)) }
                }
            }

            let profiles = archive.personaProfiles ?? []
            let positions = archive.shelfPositions ?? []
            guard unique(profiles.map(\.id)), unique(positions.map(\.bookID)) else { throw BackupError.conflictingIDs }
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
                    guard member.profileID == member.id, !member.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BackupError.unrecognizedFormat }
                    if isBlockedByTombstone(kind: .personaProfile, id: member.id, timestamp: nil) { continue }
                    member.bookFriend = checkedProgress(member.bookFriend)
                    var portable = member.portableProfile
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
                        guard savedProfilesByID[copyID] == nil, !isBlockedByTombstone(kind: .personaProfile, id: copyID, timestamp: nil) else { continue }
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
                    if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.personaProfile, member.id)) }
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
                    if touched {
                        localConv.assistanceSettings = settings
                    }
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
                if isBlockedByTombstone(kind: .memory, id: mem.id, timestamp: mem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? mem.createdAt) { continue }
                if existingMemories.contains(mem.id), let local = memoriesByID[mem.id] {
                    guard enforcingTombstones, let timestamp = mem.updatedTimestamp,
                          timestamp > (local.updatedTimestamp ?? 0) else { continue }
                    local.content = mem.content
                    local.isEnabled = mem.isEnabled
                    local.updatedTimestamp = timestamp
                    continue
                }
                // Keep valid offline edits even when the union exceeds the local entry limit.
                // PersonalMemory.entries still caps the number of memories used in a prompt.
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
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.memory, mem.id)) }
            }
            sidecars.survivingMemoryIDs = existingMemories
            sidecars.deletedMemoryIDs.removeAll { existingMemories.contains($0) }

            let localProvidersByID = Dictionary(uniqueKeysWithValues:
                localProviders.filter { existingProviders.contains($0.id) }.map { ($0.id, $0) })
            let localPresetsByID = Dictionary(uniqueKeysWithValues:
                localPresets.filter { existingPresets.contains($0.id) }.map { ($0.id, $0) })

            for p in archive.providers {
                if isBlockedByTombstone(kind: .provider, id: p.id, timestamp: p.updatedAt) { continue }
                if existingProviders.contains(p.id) {
                    if let local = localProvidersByID[p.id],
                       mergeExistingProvider(p, into: local, enforcingTombstones: enforcingTombstones) {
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
                    customHeaders: p.customHeaders.map(BackupService.portableHeader), notes: p.notes, isRestored: true
                )
                if let incomingUpdated = p.updatedAt {
                    provider.updatedAt = incomingUpdated
                }
                txContext.insert(provider)
                if enforcingTombstones, p.isEnabled, providersAwaitingCredentials.contains(p.id) {
                    txContext.insert(PendingProviderActivation(provider: provider, profileScope: profileScope))
                }
                existingProviders.insert(p.id)
                summary.providers += 1
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.provider, p.id)) }
            }

            for var p in archive.presets {
                p.thinkingBudgetTokens = min(max(0, p.thinkingBudgetTokens), 32768)
                if isBlockedByTombstone(kind: .preset, id: p.id, timestamp: nil) { continue }
                if existingPresets.contains(p.id) {
                    guard enforcingTombstones, let local = localPresetsByID[p.id] else { summary.skipped += 1; continue }
                    let current = presetSnapshot(local, bindings: localBindings)
                    guard current != p else { summary.skipped += 1; continue }
                    if let merged = try SyncProfileBaseline.merged(current, incoming: p, base: profileBase?.presets[p.id]) {
                        if merged != p { summary.keptLocalProfileChanges = true }
                        let scalarChanged = mergeExistingPreset(merged, into: local)
                        if merged.knowledgeVolumeIDs != current.knowledgeVolumeIDs || merged.memoryIDs != current.memoryIDs {
                            sidecars.updatedPresetKnowledgeBindings[p.id] = merged.knowledgeVolumeIDs ?? []
                            sidecars.updatedPresetMemoryBindings[p.id] = merged.memoryIDs.map(Set.init)
                            summary.presets += 1
                        } else if scalarChanged {
                            summary.presets += 1
                        } else { summary.skipped += 1 }
                        continue
                    }
                    let copyID = try SyncProfileBaseline.conflictID(for: p)
                    summary.keptLocalProfileChanges = true
                    guard !existingPresets.contains(copyID), !isBlockedByTombstone(kind: .preset, id: copyID, timestamp: nil) else { continue }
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
                if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.preset, p.id)) }
            }

            for var c in archive.conversations {
                c.thinkingBudgetTokens = min(max(0, c.thinkingBudgetTokens), 32768)
                var seenTargets = Set<String>()
                c.arenaTargets = Array(c.arenaTargets.filter { seenTargets.insert($0.id).inserted }.prefix(4))
                if isBlockedByTombstone(kind: .conversation, id: c.id, timestamp: c.updatedAt) {
                    continue
                }
                c.resolveLinkedPersonas(linkedProfiles)
                if var settings = c.assistanceSettings {
                    let callSeconds = PracticeMeter.validSeconds(settings.voicePractice?.callSeconds)
                    settings.voicePractice?.callSeconds = callSeconds
                    settings.bookFriend = checkedProgress(settings.bookFriend)
                    if var persona = settings.privatePersona {
                        persona.bookFriend = checkedProgress(persona.bookFriend)
                        settings.privatePersona = persona
                    }
                    for index in settings.groupMembers.indices {
                        settings.groupMembers[index].bookFriend = checkedProgress(settings.groupMembers[index].bookFriend)
                    }
                    c.assistanceSettings = settings
                }
                let localChat = existingConversations[c.id]
                var changes = localChat?.backupState.messageChanges ?? [:]
                if enforcingTombstones {
                    for (id, remote) in c.messageChanges ?? [:] where remote.supersedes(changes[id]) {
                        changes[id] = remote
                    }
                }
                if enforcingTombstones {
                    c.messages.removeAll { changes[$0.id]?.deleted == true }
                    if let leaf = c.activeLeafMessageID, changes[leaf]?.deleted == true { c.activeLeafMessageID = nil }
                    if let localChat {
                        let removed = localChat.messages.filter { changes[$0.id]?.deleted == true }
                        let removedIDs = Set(removed.map(\.id))
                        if !removed.isEmpty {
                            let remoteParents = Dictionary(uniqueKeysWithValues: c.messages.map { ($0.id, $0.parentMessageID) })
                            var removedParents = Dictionary(uniqueKeysWithValues: removed.map { ($0.id, $0.parentMessageID ?? ConversationTree.virtualRootID) })
                            for message in localChat.messages where !removedIDs.contains(message.id) {
                                guard let parent = message.parentMessageID, removedIDs.contains(parent) else { continue }
                                if let remoteParent = remoteParents[message.id] ?? nil,
                                   !removedIDs.contains(remoteParent), remoteParent != message.id,
                                   remoteParent == ConversationTree.virtualRootID || existingMessages[remoteParent]?.conversation?.id == c.id {
                                    message.parentMessageID = remoteParent
                                } else {
                                    var anchor = parent
                                    var path = Set<UUID>()
                                    while let next = removedParents[anchor] {
                                        guard path.insert(anchor).inserted else { anchor = ConversationTree.virtualRootID; break }
                                        anchor = next
                                    }
                                    if anchor == message.id { anchor = ConversationTree.virtualRootID }
                                    for id in path { removedParents[id] = anchor }
                                    message.parentMessageID = anchor
                                }
                            }
                            localChat.messages.removeAll { removedIDs.contains($0.id) }
                            if let leaf = localChat.activeLeafMessageID, removedIDs.contains(leaf) {
                                localChat.activeLeafMessageID = localChat.sortedMessages.last?.id
                            }
                            for message in removed {
                                existingMessages.removeValue(forKey: message.id)
                                txContext.delete(message)
                            }
                            sidecars.clearedHistoryIDs.append(localChat.id)
                            summary.deleted += removed.count
                        }
                    }
                    for index in c.messages.indices {
                        if let parent = c.messages[index].parentMessageID, changes[parent]?.deleted == true {
                            c.messages[index].parentMessageID = ConversationTree.virtualRootID
                        }
                    }
                } else {
                    let restoredIDs = c.messages.map(\.id).filter { changes[$0]?.deleted == true }
                    MessagePresenceChange.record(restoredIDs, deleted: false, in: &changes)
                }
                c.messageChanges = changes.isEmpty ? nil : changes
                if let localChat, localChat.backupState.messageChanges != c.messageChanges {
                    localChat.backupState.messageChanges = c.messageChanges
                }
                let missing = c.messages.filter { existingMessages[$0.id] == nil }
                let conversation: Conversation
                let localIDs: Set<UUID>
                if let local = existingConversations[c.id] {
                    if !missing.isEmpty, missing.count > maximumImportedMessagesPerConversation - local.messages.count {
                        throw BackupError.conversationMessageLimit
                    }
                    var updatedExisting = mergeOrganization(c, into: local)
                    let checkpoint = StudyCheckpoint.newest(local.assistanceSettings.studyCheckpoint, c.assistanceSettings?.studyCheckpoint)
                    let version = local.backupState.lastImportedSettings
                    let localConfiguration = snapshot(local, includeMessages: false)
                    c.preserveLocalRecipients(from: localConfiguration)
                    let incomingDigest = try c.configurationDigest()
                    let currentDigest = try localConfiguration.configurationDigest()
                    let acceptConfiguration = version.map {
                        archive.exportedAt >= $0.exportedAt && currentDigest == $0.digest
                    } ?? (c.updatedAt > local.updatedAt)
                    if acceptConfiguration && incomingDigest != currentDigest {
                        local.assistantID = c.assistantID
                        local.assistantEmoji = c.assistantEmoji
                        local.systemPrompt = c.systemPrompt
                        local.temperature = c.temperature
                        local.useCustomTemperature = c.useCustomTemperature
                        local.topP = c.topP
                        local.maxOutputTokens = c.maxOutputTokens
                        local.contextMessageLimit = c.contextMessageLimit
                        local.enableThinking = c.enableThinking
                        local.thinkingBudgetTokens = c.thinkingBudgetTokens
                        if let incomingSettings = c.assistanceSettings {
                            local.assistanceSettings = incomingSettings
                        }
                        updatedExisting = true
                    }
                    if local.assistanceSettings.studyCheckpoint != checkpoint {
                        local.assistanceSettings.studyCheckpoint = checkpoint
                        updatedExisting = true
                    }
                    if acceptConfiguration || currentDigest == incomingDigest,
                       archive.exportedAt >= (version?.exportedAt ?? .distantPast) {
                        local.backupState.lastImportedSettings = .init(digest: incomingDigest, exportedAt: archive.exportedAt)
                    }
                    if c.updatedAt > local.updatedAt { local.updatedAt = c.updatedAt; updatedExisting = true }
                    for incomingMsg in c.messages {
                        guard let localMsg = existingMessages[incomingMsg.id] else { continue }
                        let incomingMeta = sanitizedRestoredMetadata(incomingMsg.assistanceMetadata ?? AssistanceMetadata())
                        var localMeta = localMsg.assistanceMetadata
                        var metaMutated = mergeReplies(incomingMsg, into: localMsg, metadata: &localMeta,
                                                       requests: recordsByID)
                        if localMsg.role == .user, incomingMsg.role == localMsg.roleRaw,
                           let card = incomingMeta.practiceCard, card.messageID == localMsg.id,
                           localMsg.content.contains(card.quote), card.updatedAt > (localMeta.practiceCard?.updatedAt ?? .distantPast) {
                            localMeta.practiceCard = card
                            metaMutated = true
                        }
                        if enforcingTombstones, let timestamp = incomingMeta.bookmarkUpdatedTimestamp,
                           timestamp > (localMeta.bookmarkUpdatedTimestamp ?? 0) {
                            if !incomingMeta.isBookmarked { sidecars.removedBookmarks.append((c.id, localMsg.id)) }
                            localMeta.isBookmarked = incomingMeta.isBookmarked
                            localMeta.bookmarkUpdatedTimestamp = timestamp
                            metaMutated = true
                        } else if incomingMsg.role == localMsg.roleRaw && incomingMsg.content == localMsg.content &&
                                    incomingMeta.isBookmarked && !localMeta.isBookmarked &&
                                    localMeta.bookmarkUpdatedTimestamp == nil && incomingMeta.bookmarkUpdatedTimestamp == nil {
                            localMeta.isBookmarked = true
                            metaMutated = true
                        }
                        if let incoming = incomingMeta.arenaDecisions, !incoming.isEmpty {
                            let saved = localMeta.arenaDecisions ?? []
                            let savedIDs = Set(saved.map(\.id))
                            let allowed = incoming.filter {
                                $0.selectedID == localMsg.id && $0.groupID == localMsg.comparisonGroupID &&
                                    (enforcingTombstones || ($0.isDeleted != true && !savedIDs.contains($0.id)))
                            }
                            let decisions = ArenaDecision.merged(saved, allowed)
                            if decisions != localMeta.arenaDecisions {
                                localMeta.arenaDecisions = decisions
                                metaMutated = true
                            }
                        }
                        for reaction in incomingMeta.groupReactions {
                            guard localMeta.groupReactions.count < 2,
                                  !localMeta.groupReactions.contains(where: { $0.memberID == reaction.memberID }) else { continue }
                            localMeta.groupReactions.append(reaction)
                            metaMutated = true
                        }
                        if metaMutated {
                            localMsg.assistanceMetadata = localMeta
                            updatedExisting = true
                        }
                    }

                    if missing.isEmpty {
                        if updatedExisting {
                            summary.restoredConversations += 1
                        } else {
                            summary.skipped += 1
                        }
                        continue
                    }
                    conversation = local
                    localIDs = Set(local.messages.map(\.id))
                    summary.restoredConversations += 1
                } else {
                    c.assistanceSettings?.usePersonalMemory = false
                    c.assistanceSettings?.automaticRouting = false
                    c.assistanceSettings?.fallbackEnabled = false
                    c.assistanceSettings?.autoGenerateTitle = false
                    if !enforcingTombstones {
                        c.assistanceSettings?.enableAgentTools = false
                        c.assistanceSettings?.enableNativeGrounding = false
                    }
                    conversation = try restoredConversation(c, exportedAt: archive.exportedAt)
                    txContext.insert(conversation)
                    localIDs = []
                    summary.conversations += 1
                    if !enforcingTombstones { sidecars.manuallyRestoredItems.append((.conversation, c.id)) }
                }

                // Local and archived turns may diverge after a shared prefix, or after a clear.
                // Keep the locally continued branch active when both sides have unique turns.
                let archiveIDs = Set(c.messages.map(\.id))
                let divergentTails = c.messages.last.map { !localIDs.contains($0.id) } == true
                    && conversation.sortedMessages.last.map { !archiveIDs.contains($0.id) } == true
                let needsTree = !localIDs.isEmpty && (ConversationTree.usesTree(conversation)
                    || c.messages.contains { $0.parentMessageID != nil }
                    || divergentTails)
                if needsTree { ConversationTree.ensureExplicitParentLinks(in: conversation) }
                if localIDs.isEmpty { conversation.activeLeafMessageID = c.activeLeafMessageID }
                let groupsWithLocalSelection = Set(conversation.messages.filter(\.isSelectedInGroup).compactMap(\.comparisonGroupID))
                var restoredByID: [UUID: ChatMessage] = [:]

                for m in missing {
                    let message = ChatMessage(
                        id: m.id,
                        role: MessageRole(rawValue: m.role) ?? .user,
                        content: m.content,
                        reasoningContent: m.reasoningContent,
                        attachments: m.attachments.map(\.withBoundedImagePayload),
                        comparisonGroupID: m.comparisonGroupID,
                        isSelectedInGroup: m.isSelectedInGroup,
                        isStreaming: false,
                        sortIndex: m.sortIndex,
                        createdAt: m.createdAt
                    )
                    message.providerID = m.providerID
                    message.providerName = m.providerName
                    message.modelID = m.modelID
                    message.modelDisplayName = m.modelDisplayName
                    message.accentHex = m.accentHex
                    message.errorMessage = m.errorMessage
                    message.finishReason = m.finishReason
                    message.promptTokens = LLMUsage.valid(m.promptTokens)
                    message.completionTokens = LLMUsage.valid(m.completionTokens)
                    message.cachedTokens = LLMUsage.valid(m.cachedTokens)
                    message.latencyMs = LLMUsage.valid(m.latencyMs)
                    message.thinkingDurationMs = LLMUsage.valid(m.thinkingDurationMs)
                    message.synthesisSourceDigest = m.synthesisSourceDigest
                    message.parentMessageID = m.parentMessageID
                    if let originalMeta = m.assistanceMetadata {
                        message.assistanceMetadata = sanitizedRestoredMetadata(originalMeta)
                    }
                    if let reqID = m.latestRequestID, let linked = recordsByID[reqID],
                       linked.conversationID == c.id, linked.messageID == m.id {
                        message.latestRequest = linked
                    } else if let latestID = latestByMessage[m.id], let fallbackLinked = recordsByID[latestID],
                              fallbackLinked.conversationID == c.id, fallbackLinked.messageID == m.id {
                        message.latestRequest = fallbackLinked
                    }
                    if let group = m.comparisonGroupID, groupsWithLocalSelection.contains(group) {
                        message.isSelectedInGroup = false
                    }
                    message.conversation = conversation
                    txContext.insert(message)
                    restoredByID[m.id] = message
                    summary.messages += 1
                }
                conversation.normalizeMessageOrderIfNeeded()
                if needsTree {
                    let archiveOrder = c.messages.compactMap { restoredByID[$0.id] ?? existingMessages[$0.id] }
                    _ = ConversationTree.linkHistory(archiveOrder, preserving: localIDs)
                }
                conversation.recomputeSummary()
            }

        case .legacy(let conversations):
            guard conversations.allSatisfy({ $0.messages.count <= maximumImportedMessagesPerConversation }) else {
                throw BackupError.conversationMessageLimit
            }
            let existing = try txContext.fetch(FetchDescriptor<Conversation>())
            var importedIDs = Set(existing.map(\.id) + existing.compactMap { $0.backupState.legacyImportID })
            var recognized = Set<UUID>()
            // Text exports predate UUIDs. Recognize exact imports made by older versions too.
            let byDate = Dictionary(grouping: existing, by: \.updatedAt)
            var occurrences: [UUID: Int] = [:]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            for legacy in conversations {
                let digest = UUID(contentOf: try encoder.encode(legacy))
                let ordinal = occurrences[digest, default: 0]
                occurrences[digest] = ordinal + 1
                let id = UUID(contentOf: Data("iosbox.legacy.chat/\(digest)/\(ordinal)".utf8))
                guard importedIDs.insert(id).inserted else { summary.skipped += 1; continue }
                if let prior = byDate[legacy.updatedAt]?.first(where: {
                    !recognized.contains($0.id) && $0.backupState.legacyImportID == nil &&
                    $0.id != id && legacy.matches($0)
                }) {
                    prior.backupState.legacyImportID = id
                    recognized.insert(prior.id)
                    summary.skipped += 1
                    continue
                }
                let conversation = Conversation(id: id, title: legacy.title, systemPrompt: legacy.systemPrompt)
                conversation.backupState.legacyImportID = id
                conversation.updatedAt = legacy.updatedAt
                conversation.createdAt = legacy.messages.first?.createdAt ?? legacy.updatedAt
                txContext.insert(conversation)
                for (index, m) in legacy.messages.enumerated() {
                    let message = ChatMessage(
                        id: UUID(contentOf: Data("iosbox.legacy.message/\(id)/\(index)".utf8)),
                        role: MessageRole(rawValue: m.role) ?? .user,
                        content: m.content,
                        reasoningContent: m.reasoning,
                        sortIndex: index,
                        createdAt: m.createdAt
                    )
                    message.modelID = m.model
                    message.modelDisplayName = m.model
                    message.providerName = m.provider
                    message.conversation = conversation
                    txContext.insert(message)
                    summary.messages += 1
                }
                summary.conversations += 1
                conversation.recomputeSummary()
            }
        }

        return summary
    }
}
