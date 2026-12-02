import Foundation
import SwiftData
import Observation
import os

enum TokenEstimator {
    struct Estimate {
        let inputTokens: Int
        let cost: InputCost?
        var estimatedCostText: String? { cost.map { RequestLedger.costText($0.amount, currency: $0.currency) } }
    }

    struct InputCost {
        let amount: Double
        let currency: String
    }

    /// Keep only a total. Tracking properties read by the history builder covers branch
    /// changes, Arena selection, attachment edits and context dividers.
    private final class HistoryEstimate: Observable, @unchecked Sendable {
        let hasMedia: Bool
        let hasBody: Bool
        let api: APIProtocolType
        @MainActor var tokens = 0
        private let valid = OSAllocatedUnfairLock(initialState: true)
        private let registrar = ObservationRegistrar()

        init(hasMedia: Bool, hasBody: Bool, api: APIProtocolType) {
            self.hasMedia = hasMedia
            self.hasBody = hasBody
            self.api = api
        }

        var isValid: Bool {
            registrar.access(self, keyPath: \.isValid)
            return valid.withLock { $0 }
        }

        func invalidate() {
            registrar.withMutation(of: self, keyPath: \.isValid) {
                valid.withLock { $0 = false }
            }
        }
    }

    @MainActor private static let histories = NSMapTable<Conversation, HistoryEstimate>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    private static let cachedTavilyPresence: OSAllocatedUnfairLock<Bool?> = {
        let lock = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        NotificationCenter.default.addObserver(
            forName: Notification.Name("IOSBoxCredentialsChanged"),
            object: nil,
            queue: nil
        ) { _ in
            lock.withLock { $0 = nil }
        }
        return lock
    }()

    private static func hasTavilySearchKey() -> Bool {
        if let cached = cachedTavilyPresence.withLock({ $0 }) {
            return cached
        }
        let present = !KeychainService.shared.loadSecret(account: TavilySearchClient.keychainAccount).isEmpty
        cachedTavilyPresence.withLock { $0 = present }
        return present
    }

    @MainActor
    private static func historyTokens(in conversation: Conversation, hasMedia: Bool, hasBody: Bool, api: APIProtocolType) -> Int {
        if let cached = histories.object(forKey: conversation), cached.hasMedia == hasMedia,
           cached.hasBody == hasBody, cached.api == api, cached.isValid { return cached.tokens }

        let entry = HistoryEstimate(hasMedia: hasMedia, hasBody: hasBody, api: api)
        entry.tokens = withObservationTracking {
            // Reserve the draft's position in both the context limit and the media window.
            // Its actual text and attachments can then change without decoding historical blobs.
            let sampleText = hasBody ? "x" : ""
            let sampleMedia = hasMedia ? [MessageAttachment(kind: .image, fileName: "", mimeType: "image/png",
                                                            dataBase64: "", extractedText: nil, byteSize: 0)] : []
            let draft = ChatMessage(role: .user, content: sampleText, attachments: sampleMedia)
            let messages = ConversationTree.activeMessages(in: conversation) + [draft]
            let history: [LLMPromptMessage]
            if conversation.isGroupMode, let member = conversation.activeGroupMembers.first {
                history = GroupDiscussionCoordinator.buildPromptHistory(messages: messages, for: member,
                                                                         limit: conversation.contextMessageLimit,
                                                                         loadBinaryPayloads: false)
            } else {
                history = PromptAssembler.buildPromptHistory(messages: messages, limit: conversation.contextMessageLimit,
                                                             conversation: conversation, loadBinaryPayloads: false)
            }
            return history.reduce(0) { $0 + estimateTokens(for: $1.content, attachments: $1.attachments, api: api, role: $1.role) + 4 }
                - estimateTokens(for: sampleText, attachments: sampleMedia, api: api)
        } onChange: { [weak entry] in
            entry?.invalidate()
        }
        histories.setObject(entry, forKey: conversation)
        _ = entry.isValid // Register the initial SwiftUI render for invalidations too.
        return entry.tokens
    }

    /// Lightweight heuristic: CJK characters count ~1.2 tokens, ASCII/Latin ~0.35 tokens per character,
    /// plus a fixed overhead per image attachment. Intended purely as a pre-send magnitude hint.
    static func estimateTokens(for text: String, attachments: [MessageAttachment] = [],
                               api: APIProtocolType = .openAICompatible, role: MessageRole = .user) -> Int {
        var total = 0.0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 {
                total += 1.25
            } else if scalar.isASCII {
                total += 0.30
            } else {
                total += 0.75
            }
        }
        var hasPart = !text.isEmpty
        for att in attachments {
            switch att.kind {
            case .image:
                total += 850
                hasPart = true
            case .document:
                let sendsFile: Bool
                switch api {
                case .openAICompatible: sendsFile = att.hasRequestedPDFFile
                case .openAIResponses: sendsFile = att.mimeType == "application/pdf" && (att.blobDigest != nil || att.dataBase64?.isEmpty == false)
                case .anthropic, .gemini: sendsFile = att.mimeType == "application/pdf" && att.hasBinaryPayload
                }
                if role == .user, sendsFile {
                    let pages = att.textCoverage?.totalPages ?? max(1, att.byteSize / 45_000)
                    total += Double(max(1, min(pages, 120)) * 1_500)
                    hasPart = true
                } else if api == .openAIResponses {
                    if role == .user, let extracted = att.extractedText, !extracted.isEmpty {
                        total += Double(estimateTokens(for: "[\(att.fileName)]\n\(extracted)"))
                        hasPart = true
                    }
                } else {
                    let sentText = LLMClient.composeTextWithDocuments(text: "", attachments: [att], includePDFText: api == .openAICompatible)
                    total += Double(estimateTokens(for: sentText))
                    hasPart = hasPart || !sentText.isEmpty
                }
            }
        }
        if !attachments.isEmpty, !hasPart, api == .openAIResponses {
            total += Double(estimateTokens(for: OpenAIResponsesAdapter.attachmentPlaceholder(for: attachments)))
        }
        return Int(ceil(total))
    }

    @MainActor
    static func estimateUpcomingInput(
        conversation: Conversation,
        providers: [ProviderConfig],
        draftText: String,
        attachments: [MessageAttachment],
        quotedText: String?,
        target: ResolvedModelTarget?,
        omitMemory: Bool = false,
        omitKnowledge: Bool = false,
        selectedMemoryIDs: Set<UUID>? = nil
    ) -> Estimate {
        let effectiveTarget = target ?? (conversation.isGroupMode ? conversation.activeGroupMembers.first?.target : nil)
            ?? conversation.primaryTarget
        let api = effectiveTarget?.protocolType ?? .openAICompatible
        let renderedSystem = PromptTemplateEngine.render(conversation.systemPrompt, target: effectiveTarget)
        var tokens = estimateTokens(for: renderedSystem)
        if let friend = conversation.activeBookFriend {
            tokens += estimateTokens(for: friend.systemInstruction)
            // Actual passages vary by topic. Use the previous reply as a local estimate.
            if let prior = conversation.sortedMessages.last(where: { $0.role == .assistant })?.assistanceMetadata.bookReply,
               let reference = try? prior.referenceText() { tokens += estimateTokens(for: reference) }
        }
        if conversation.isGroupMode, let firstMember = conversation.activeGroupMembers.first {
            tokens += estimateTokens(for: firstMember.rolePrompt) + 180
        } else if !conversation.isArenaMode, let persona = conversation.assistanceSettings.privatePersona {
            tokens += estimateTokens(for: persona.rolePrompt)
            if !omitMemory, let pid = persona.profileID,
               let friendMem = FriendMemoryStore.shared.promptBlock(
                for: .persona(profileID: pid, name: persona.name, emoji: persona.avatarEmoji)
               ) {
                tokens += estimateTokens(for: friendMem.text)
            }
        }
        if let bf = conversation.activeBookFriend, !conversation.isGroupMode, !omitMemory,
           let friendMem = FriendMemoryStore.shared.promptBlock(for: .bookFriend(bf)) {
            tokens += estimateTokens(for: friendMem.text)
        }
        if AppPreferences.shared.autoRollingSummaryEnabled,
           conversation.contextMessageLimit > 0,
           !conversation.isGroupMode, !conversation.isArenaMode,
           let summary = RollingContextSummaryStore.shared.summary(for: conversation.id) {
            let active = ConversationTree.activeMessages(in: conversation)
            let dividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
            let dropped = RollingContextSummaryStore.droppedMessages(
                from: ChatEngine.shared.eligiblePromptContext(active),
                limit: conversation.contextMessageLimit
            )
            if RollingContextSummaryStore.isSummaryValid(summary, dropped: dropped, latestContextDividerID: dividerID) {
                tokens += estimateTokens(for: RollingContextSummaryStore.promptBlock(for: summary))
            }
        }
        let allowedIDs = PersonalMemory.allowedIDs(in: conversation.assistanceSettings.scopedMemoryIDs, selecting: selectedMemoryIDs)
        if conversation.assistanceSettings.usePersonalMemory && !omitMemory, allowedIDs?.isEmpty != true,
           let ctx = conversation.modelContext,
           let mem = try? PersonalMemory.prompt(in: ctx, allowedIDs: allowedIDs, topic: draftText),
           mem.count > 0 {
            tokens += estimateTokens(for: mem.text)
        }
        if !conversation.isArenaMode && !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools {
            let hasTavilyKey = hasTavilySearchKey()
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            for tool in AgentToolRunner.definitions(hasTavilyKey: hasTavilyKey, hasKnowledgeBase: hasKB) {
                tokens += estimateTokens(for: tool.name + " " + tool.description + " " + tool.parametersSchemaJSON)
            }
        }
        let quote = quotedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = ChatEngine.promptContent(draftText.trimmingCharacters(in: .whitespacesAndNewlines),
                                            quotedExcerpt: quote.map { String($0.prefix(1200)) },
                                            separator: conversation.isGroupMode ? "\n" : "\n\n")
        tokens += historyTokens(in: conversation, hasMedia: attachments.contains(where: \.hasBinaryPayload),
                                hasBody: !body.isEmpty, api: api)
        tokens += estimateTokens(for: body, attachments: attachments, api: api)

        return pricedEstimate(tokens: tokens, target: effectiveTarget, providers: providers)
    }

    static func pricedEstimate(tokens: Int, target effectiveTarget: ResolvedModelTarget?, providers: [ProviderConfig]) -> Estimate {
        var inputCost: InputCost?
        if let effectiveTarget,
           let provider = providers.first(where: { $0.id == effectiveTarget.providerID }),
           let spec = provider.models.first(where: { $0.id == effectiveTarget.modelID }),
           let price = RequestRecord.validPrice(spec.inputPricePerMillion),
           let currency = spec.priceCurrency,
           RequestRecord.currencies.contains(currency) {
            let cost = Double(tokens) * price / 1_000_000.0
            inputCost = InputCost(amount: cost, currency: currency)
        }
        return Estimate(inputTokens: tokens, cost: inputCost)
    }
}
