import Foundation
import FugueCore
import SwiftData

/// Isolates the Coach JSON store's optional SwiftData interoperability
/// (explicit export to a Chat `Conversation` and non-destructive legacy `voicePractice` absorption).
enum CoachSwiftDataBridge {
    @MainActor
    static func exportFreeSessionToConversation(
        _ session: CoachPracticeSession,
        target: ResolvedModelTarget? = nil,
        in context: ModelContext
    ) throws -> Conversation {
        let title = String(localized: "口语陪练 · \(session.displayTitle)")
        let chat = Conversation(title: title, primaryTarget: target)
        context.insert(chat)
        var parent = ConversationTree.virtualRootID
        for (idx, turn) in session.turns.enumerated() where turn.interrupted != true {
            let role: MessageRole = turn.speaker == .learner ? .user : .assistant
            var content = turn.text
            if role == .user, let recast = turn.nativeRecast, !recast.isEmpty {
                content += "\n\n> " + String(localized: "地道改写：\(recast)")
            }
            let msg = ChatMessage(
                role: role,
                content: content,
                target: role == .assistant ? target : nil,
                sortIndex: idx,
                createdAt: turn.createdAt
            )
            msg.parentMessageID = parent
            msg.conversation = chat
            context.insert(msg)
            parent = msg.id
        }
        if parent != ConversationTree.virtualRootID {
            chat.activeLeafMessageID = parent
        }
        try context.save()
        return chat
    }

    @MainActor
    static func absorbLegacyVoicePractice(
        into state: inout CoachPersistedState,
        in context: ModelContext
    ) throws -> Bool {
        let descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.assistanceSettingsData != nil },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let legacyChats = try context.fetch(descriptor)

        var changed = false
        let existingSessionIDs = Set(state.freePracticeSessions.map(\.id))
        let deletedSessionIDs = state.deletedFreeSessionIDs ?? [:]
        let removedCardKeys = state.removedReviewCards ?? [:]

        for chat in legacyChats {
            guard let legacy = chat.assistanceSettings.voicePractice else { continue }
            let language = legacy.profile.language

            // 1. Absorb legacy SRS PracticeCards into cross-provider reviewCards
            for card in LanguagePractice.cards(in: chat) {
                let imported = CoachReviewCard(
                    id: card.messageID,
                    language: language,
                    expression: card.expression,
                    quote: card.quote,
                    note: card.note,
                    sourceSessionID: chat.id,
                    due: card.due,
                    successes: card.successes,
                    updatedAt: card.updatedAt
                )
                let key = imported.dedupeKey
                guard (removedCardKeys[key] ?? .distantPast) < imported.updatedAt else { continue }
                if let existingIdx = state.reviewCards.firstIndex(where: { $0.dedupeKey == key }) {
                    if imported.updatedAt > state.reviewCards[existingIdx].updatedAt {
                        state.reviewCards[existingIdx].due = imported.due
                        state.reviewCards[existingIdx].successes = imported.successes
                        state.reviewCards[existingIdx].updatedAt = imported.updatedAt
                        changed = true
                    }
                } else {
                    state.reviewCards.append(imported)
                    changed = true
                }
            }

            // 2. Absorb legacy session history if not already migrated or deleted
            guard !existingSessionIDs.contains(chat.id),
                  deletedSessionIDs[chat.id.uuidString] == nil else {
                continue
            }
            let interruptedSet = legacy.interruptedTutorIDs ?? []
            let turns: [EnglishRoleplayTurn] = chat.sortedMessages.compactMap { msg in
                guard msg.role == .user || msg.role == .assistant else { return nil }
                let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let card = msg.assistanceMetadata.practiceCard
                return EnglishRoleplayTurn(
                    id: msg.id,
                    speaker: msg.role == .user ? .learner : .tutor,
                    text: text,
                    grammarCorrection: card?.note,
                    nativeRecast: card?.expression,
                    interrupted: interruptedSet.contains(msg.id) ? true : nil,
                    createdAt: msg.createdAt
                )
            }
            let session = CoachPracticeSession(
                id: chat.id,
                profile: legacy.profile,
                lastMode: .realtime,
                turns: turns,
                targets: legacy.targets.map {
                    CoachPracticeTargetOutcome(id: $0.id, expression: $0.expression, recalled: $0.recalled)
                },
                callSeconds: PracticeMeter.validSeconds(legacy.callSeconds) ?? 0,
                isResumable: legacy.isResumable == true,
                reviewed: legacy.reviewed,
                incompleteTranscript: legacy.incompleteTranscript == true,
                preferredProviderID: legacy.providerID,
                preferredRealtimeModelID: legacy.realtimeModelID,
                createdAt: chat.createdAt,
                updatedAt: chat.updatedAt
            )
            state.freePracticeSessions.append(session)
            changed = true
        }
        if changed {
            state.freePracticeSessions.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }
        }
        return changed
    }
}

extension CoachRuntime {
    func exportFreeSessionToConversation(
        _ session: CoachPracticeSession,
        target: ResolvedModelTarget? = nil,
        in context: ModelContext
    ) throws -> Conversation {
        try CoachSwiftDataBridge.exportFreeSessionToConversation(session, target: target, in: context)
    }

    func absorbLegacyVoicePracticeIfNeeded(in context: ModelContext, force: Bool = false) {
        guard loadFailure == nil, force || !didAbsorbLegacySessions else { return }
        var nextState = snapshotState
        do {
            if try CoachSwiftDataBridge.absorbLegacyVoicePractice(into: &nextState, in: context) {
                try commit(nextState)
            }
            didAbsorbLegacySessions = true
        } catch {
            didAbsorbLegacySessions = false
            reportLegacyImportFailure(error)
        }
    }
}
