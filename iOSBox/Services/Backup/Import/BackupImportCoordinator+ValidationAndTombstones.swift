import Foundation
import FugueCore
import SwiftData
import FuguePersistence

extension BackupImportCoordinator {
    static func validateArchiveBeforeMutation(
        _ archive: BackupArchive,
        existingConversations: [UUID: Conversation],
        existingMessages: [UUID: ChatMessage],
        importBlobStore: CASBlobStore
    ) throws {
        func unique(_ ids: [UUID]) -> Bool { Set(ids).count == ids.count }
        guard archive.conversations.allSatisfy({ $0.messages.count <= BackupArchiveValidator.maximumImportedMessagesPerConversation }) else {
            throw BackupError.conversationMessageLimit
        }
        try archive.validateWorkspace()
        var owners = [UUID: UUID]()
        var remainingRevisionBudget = BackupArchiveValidator.maximumArchiveRevisions
        for conversation in archive.conversations {
            for message in conversation.messages {
                guard message.id != ConversationTree.virtualRootID,
                      owners.updateValue(conversation.id, forKey: message.id) == nil else { throw BackupError.conflictingIDs }
                try BackupArchiveValidator.countRevisions(in: message, remaining: &remainingRevisionBudget)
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
        }
        let incomingRequests = archive.requests ?? []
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
        guard blindCases.count <= LegacyModelEvaluations.maximumCases,
              unique(blindCases.map(\.id)),
              blindCases.allSatisfy({ $0.rounds.count <= LegacyModelEvaluations.maximumRoundsPerCase && unique($0.rounds.map(\.id)) && MessageAttachment.encodedPayloadSize($0.attachments, in: importBlobStore) != nil }) else {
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
              unique(incomingRequests.map(\.id)),
              unique(incomingMemories.map(\.id)),
              unique(incomingBooks.map(\.id)) else {
            throw BackupError.conflictingIDs
        }

        guard incomingMemories.count <= PersonalMemory.maximumMergedCount else { throw BackupError.personalMemoryLimit }
        for mem in incomingMemories {
            let trimmed = mem.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, mem.content.count <= PersonalMemory.maximumCharacters else {
                throw BackupError.unrecognizedFormat
            }
        }

        for conversation in archive.conversations {
            var groupParents: [UUID: UUID] = [:]
            for msg in existingConversations[conversation.id]?.messages ?? [] {
                if let group = msg.comparisonGroupID { groupParents[group] = msg.parentMessageID ?? ConversationTree.virtualRootID }
            }
            var parents = [UUID: UUID]()
            for incoming in conversation.messages {
                if let parent = incoming.parentMessageID, parent != ConversationTree.virtualRootID {
                    if let owner = owners[parent] ?? existingMessages[parent]?.conversation?.id, owner != conversation.id {
                        throw BackupError.conflictingIDs
                    }
                    parents[incoming.id] = parent
                }
                if let group = incoming.comparisonGroupID {
                    let parent = incoming.parentMessageID ?? ConversationTree.virtualRootID
                    if let existing = groupParents[group], existing != parent { throw BackupError.conflictingIDs }
                    groupParents[group] = parent
                }
                if let local = existingMessages[incoming.id], local.conversation?.id != conversation.id {
                    throw BackupError.conflictingIDs
                }
            }
            try validateParents(parents)
        }
    }

    /// Tag each chain by its starting node. A revisit within that chain is a
    /// cycle. A previously validated ancestor can be shared by many branches.
    static func validateParents(_ parents: [UUID: UUID]) throws {
        var visited = [UUID: UUID]()
        for start in parents.keys where visited[start] == nil {
            var cursor = start
            while let parent = parents[cursor], visited[cursor] == nil {
                visited[cursor] = start
                cursor = parent
            }
            if visited[cursor] == start { throw BackupError.conflictingIDs }
        }
    }

    static func applyTombstoneDeletions(
        archive: BackupArchive,
        localProviders: [ProviderConfig],
        localPresets: [AssistantPreset],
        localMemories: [PersonalMemory],
        existingProviders: inout Set<UUID>,
        existingPresets: inout Set<UUID>,
        existingMemories: inout Set<UUID>,
        existingConversations: inout [UUID: Conversation],
        existingMessages: inout [UUID: ChatMessage],
        isBlockedByTombstone: (SyncEntityKind, UUID, Date?) -> Bool,
        txContext: ModelContext,
        sidecars: inout BackupPostCommitSidecarUpdates,
        summary: inout ImportSummary
    ) throws {
        let incomingBookDates = Dictionary(
            (archive.books ?? []).map { ($0.id, $0.importedAt) },
            uniquingKeysWith: { max($0, $1) }
        )
        for localBook in try txContext.fetch(FetchDescriptor<BookVolume>()) {
            let effectiveTimestamp = max(localBook.importedAt, incomingBookDates[localBook.id] ?? .distantPast)
            if isBlockedByTombstone(.book, localBook.id, effectiveTimestamp) {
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
            if isBlockedByTombstone(.personaProfile, savedProfile.id, nil) {
                txContext.delete(savedProfile)
                sidecars.deletedSyncEntities.insert(.init(kind: .personaProfile, id: savedProfile.id))
                summary.deleted += 1
            }
        }
        for localMem in localMemories {
            if isBlockedByTombstone(.memory, localMem.id, localMem.updatedTimestamp.map(Date.init(timeIntervalSince1970:)) ?? localMem.createdAt) {
                txContext.delete(localMem)
                existingMemories.remove(localMem.id)
                sidecars.deletedMemoryIDs.append(localMem.id)
                summary.deleted += 1
            }
        }
        let incomingProviderDates = Dictionary(uniqueKeysWithValues: archive.providers.compactMap { p in p.updatedAt.map { (p.id, $0) } })
        for localProvider in localProviders {
            if isBlockedByTombstone(.provider, localProvider.id, max(localProvider.updatedAt, incomingProviderDates[localProvider.id] ?? .distantPast)) {
                let credID = localProvider.credentialID
                sidecars.deletedKeychainAccounts.append(credID.uuidString)
                sidecars.deletedKeychainAccounts.append(KeychainService.extraKeysAccount(providerID: credID))
                sidecars.deletedKeychainAccounts.append(ChatGPTPlanSession.account(credID))
                for header in localProvider.customHeaders where header.isSecret {
                    sidecars.deletedKeychainAccounts.append(KeychainService.headerAccount(providerID: credID, headerID: header.id))
                }
                txContext.delete(localProvider)
                if let activation = try PendingProviderActivation.find(localProvider.id, in: txContext) { txContext.delete(activation) }
                sidecars.deletedSyncEntities.insert(.init(kind: .provider, id: localProvider.id))
                existingProviders.remove(localProvider.id)
                summary.deleted += 1
            }
        }
        for localPreset in localPresets {
            if isBlockedByTombstone(.preset, localPreset.id, nil) {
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
            if isBlockedByTombstone(.conversation, convID, effectiveTimestamp) {
                for msg in localConv.messages { existingMessages.removeValue(forKey: msg.id) }
                txContext.delete(localConv)
                existingConversations.removeValue(forKey: convID)
                sidecars.deletedConversationIDs.append(convID)
                summary.deleted += 1
            }
        }
    }
}
