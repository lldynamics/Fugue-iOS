import Foundation
import SwiftData
import os
import FugueCore
import FugueLLM

enum TokenEstimator {
    struct Estimate {
        let inputTokens: Int
        let cost: InputCost?
        var history = 0
        var memory = 0
        var question = 0
        var references = 0
        var attachments = 0
        var instructions: Int { max(0, inputTokens - history - memory - question - references - attachments) }
        var estimatedCostText: String? { cost.map { RequestLedger.costText($0.amount, currency: $0.currency) } }
    }

    struct InputCost {
        let amount: Double
        let currency: String
    }

    /// Keep only a total. Tracking properties read by the history builder covers branch
    /// changes, Arena selection, attachment edits and context dividers.
    private final class HistoryEstimate: Sendable {
        let hasMedia: Bool
        let hasBody: Bool
        let api: APIProtocolType
        @MainActor var retryReplyID: UUID?
        @MainActor var draftCost: Int?
        @MainActor var tokens = 0
        @MainActor var selection: TurnHistorySelection?
        let validity = ObservedCacheValidity()

        init(hasMedia: Bool, hasBody: Bool, api: APIProtocolType) {
            self.hasMedia = hasMedia
            self.hasBody = hasBody
            self.api = api
        }
    }

    // The composer, context preview and model picker can observe different estimates
    // for the same chat at once. Evicting one while rendering another would notify
    // the first view again via ObservedCacheValidity.deinit.
    @MainActor private final class HistoryVariants {
        var recent: [HistoryEstimate] = []
    }

    @MainActor private static let histories = NSMapTable<Conversation, HistoryVariants>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    private static let cachedTavilyPresence: OSAllocatedUnfairLock<Bool?> = {
        let lock = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        NotificationCenter.default.addObserver(
            forName: .iosBoxCredentialsChanged,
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
        let present = WebSearchClient.isConfigured
        cachedTavilyPresence.withLock { $0 = present }
        return present
    }

    @MainActor
    private static func historyTokens(in conversation: Conversation, hasMedia: Bool, hasBody: Bool, api: APIProtocolType, selection: TurnHistorySelection?, draftCost: Int?, retryReplyID: UUID?) -> Int {
        let variants: HistoryVariants
        if let existing = histories.object(forKey: conversation) {
            variants = existing
        } else {
            variants = HistoryVariants()
            histories.setObject(variants, forKey: conversation)
        }
        if let index = variants.recent.firstIndex(where: {
            $0.hasMedia == hasMedia && $0.hasBody == hasBody && $0.api == api && $0.selection == selection && $0.draftCost == draftCost && $0.retryReplyID == retryReplyID
        }) {
            let cached = variants.recent.remove(at: index)
            if cached.validity.isValid {
                variants.recent.append(cached)
                return cached.tokens
            }
        }

        let entry = HistoryEstimate(hasMedia: hasMedia, hasBody: hasBody, api: api)
        entry.selection = selection
        entry.draftCost = draftCost
        entry.retryReplyID = retryReplyID
        entry.tokens = entry.validity.tracking {
            // Reserve the draft's position in both the context limit and the media window.
            // Its actual text and attachments can then change without decoding historical blobs.
            let sampleText = hasBody ? "x" : ""
            let sampleMedia = hasMedia ? [MessageAttachment(kind: .image, fileName: "", mimeType: "image/png",
                                                            dataBase64: "", extractedText: nil, byteSize: 0)] : []
            let draft = ChatMessage(role: .user, content: sampleText, attachments: sampleMedia)
            if let selection { draft.assistanceMetadata.historySelection = selection }
            let messages = TurnRetry.prior(in: conversation, replyID: retryReplyID) + [draft]
            let history = PromptAssembler.buildPromptHistory(messages: messages, limit: conversation.contextMessageLimit,
                                                             conversation: conversation, loadBinaryPayloads: false, draftCost: draftCost)
            return history.reduce(0) { $0 + estimateTokens(for: $1.content, attachments: $1.attachments, api: api, role: $1.role, estimateStoredDocumentText: true) + 4 }
                - estimateTokens(for: sampleText, attachments: sampleMedia, api: api)
        }
        // Bound the number of manual message selections retained per live conversation.
        if variants.recent.count >= 12 { variants.recent.removeFirst() }
        variants.recent.append(entry)
        _ = entry.validity.isValid // Register the initial SwiftUI render for invalidations too.
        return entry.tokens
    }

    /// Lightweight heuristic: CJK characters count ~1.2 tokens, ASCII/Latin ~0.35 tokens per character,
    /// plus a fixed overhead per image attachment. Intended purely as a pre-send magnitude hint.
    static func estimateTokens(for text: String, attachments: [MessageAttachment] = [],
                               api: APIProtocolType = .openAICompatible, role: MessageRole = .user,
                               estimateStoredDocumentText: Bool = false) -> Int {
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
                } else if estimateStoredDocumentText, att.extractedText == nil, let digest = att.extractedTextDigest,
                          api != .openAIResponses || role == .user,
                          let url = try? CASBlobStore.shared.fileURL(forDigest: digest),
                          let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    // Outbound requests hydrate this text. Estimate its size without reading the document on the UI thread.
                    total += Double(min(bytes, MessageAttachment.maximumRequestTextBytes)) / 2
                    hasPart = true
                } else if api == .openAIResponses {
                    if role == .user, let extracted = att.extractedText, !extracted.isEmpty {
                        total += Double(estimateTokens(for: LLMMessagePreprocessor.composeTextWithDocuments(text: "", attachments: [att], includePDFText: true)))
                        hasPart = true
                    }
                } else {
                    let sentText = LLMMessagePreprocessor.composeTextWithDocuments(text: "", attachments: [att], includePDFText: api == .openAICompatible)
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

    /// Pure draft work shared by the composer and model picker. SwiftData objects never
    /// cross actors, and the synchronous send review uses the same calculation.
    struct DraftInput: Equatable, Sendable {
        let text: String
        let attachments: [MessageAttachment]
        let quote: String?
        let materials: [ChatMaterial]?
        let group: Bool
        let windowAPI: APIProtocolType

        func measure(for apis: Set<APIProtocolType>) -> DraftMeasurement {
            let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let excerpt = quote?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = PromptAssembler.promptContent(question,
                quotedExcerpt: excerpt.map { ChatMaterial.excerpt($0, items: materials) },
                separator: group ? "\n" : "\n\n")
            let questionTokens = estimateTokens(for: question)
            let textTokens = body == question ? questionTokens : estimateTokens(for: body)
            var payload: [APIProtocolType: Int] = [:]
            for api in apis.union([windowAPI]) {
                payload[api] = attachments.isEmpty ? textTokens : estimateTokens(
                    for: body, attachments: attachments, api: api, estimateStoredDocumentText: true)
            }
            return DraftMeasurement(hasBody: !body.isEmpty, question: questionTokens,
                                    text: textTokens, payload: payload)
        }

        @concurrent func measureInBackground(for apis: Set<APIProtocolType>) async -> DraftMeasurement {
            measure(for: apis)
        }
    }

    struct DraftMeasurement: Sendable {
        let hasBody: Bool
        let question: Int
        let text: Int
        let payload: [APIProtocolType: Int]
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
        selectedMemoryIDs: Set<UUID>? = nil,
        quotedMaterials: [ChatMaterial]? = nil,
        historySelection: TurnHistorySelection? = nil,
        retryReplyID: UUID? = nil,
        review: TurnReviewPrompt? = nil,
        measuredDraft: DraftMeasurement? = nil
    ) -> Estimate {
        let effectiveTarget = target ?? (conversation.isGroupMode ? conversation.activeGroupMembers.first?.target : nil)
            ?? conversation.primaryTarget
        let api = effectiveTarget?.protocolType ?? .openAICompatible
        let system = conversation.assistanceSettings.studyCheckpoint?.tutoringPrompt(base: conversation.systemPrompt) ?? conversation.systemPrompt
        let renderedSystem = PromptTemplateEngine.renderChatSystemPrompt(system, target: effectiveTarget)
        var memoryTokens = 0
        var tokens = estimateTokens(for: renderedSystem)
        if let friend = conversation.activeBookFriend {
            tokens += estimateTokens(for: friend.systemInstruction)
            // Actual passages vary by topic. Use the previous reply as a local estimate.
            if let prior = conversation.sortedMessages.last(where: { $0.role == .assistant })?.assistanceMetadata.bookReply,
               let reference = try? prior.referenceText() { tokens += estimateTokens(for: reference) }
        }
        if conversation.isGroupMode, let firstMember = conversation.activeGroupMembers.first {
            tokens += estimateTokens(for: firstMember.rolePrompt) + 180
        } else if let persona = conversation.assistanceSettings.privatePersona {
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
        if historySelection == nil, AppPreferences.shared.autoRollingSummaryEnabled,
           conversation.contextMessageLimit > 0,
           !conversation.isGroupMode,
           let summary = RollingContextSummaryStore.shared.summary(for: conversation.id) {
            let active = review?.prior ?? TurnRetry.prior(in: conversation, replyID: retryReplyID)
            let dividerID = active.last(where: { $0.assistanceMetadata.isContextDivider })?.id
            let dropped = RollingContextSummaryStore.droppedMessages(
                from: PromptAssembler.eligiblePromptContext(active),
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
            memoryTokens = estimateTokens(for: mem.text)
            tokens += memoryTokens
        }
        if let review {
            for tool in review.tools {
                tokens += estimateTokens(for: tool.name + " " + tool.description + " " + tool.parametersSchemaJSON)
            }
            let history = review.messages.reduce(0) { sum, message in
                sum + estimateTokens(for: message.content, attachments: message.attachments,
                                     api: api, role: message.role, estimateStoredDocumentText: true) + 4
            }
            var estimate = pricedEstimate(tokens: tokens + history, target: effectiveTarget, providers: providers)
            estimate.history = history
            estimate.memory = memoryTokens
            return estimate
        }
        if !conversation.isGroupMode && conversation.assistanceSettings.enableAgentTools {
            let hasTavilyKey = hasTavilySearchKey()
            let hasKB = !omitKnowledge && !conversation.assistanceSettings.knowledgeVolumeIDs.isEmpty
            for tool in AgentToolRunner.definitions(hasTavilyKey: hasTavilyKey, hasKnowledgeBase: hasKB, mcpTools: MCPServerStore.shared.activeToolDefinitions()) {
                tokens += estimateTokens(for: tool.name + " " + tool.description + " " + tool.parametersSchemaJSON)
            }
        }
        let budget = AppPreferences.shared.historyTextBudget
        let windowAPI = conversation.isGroupMode ? .openAICompatible : conversation.primaryTarget?.protocolType ?? .openAICompatible
        let measured: DraftMeasurement
        if let measuredDraft, measuredDraft.payload[api] != nil, measuredDraft.payload[windowAPI] != nil {
            measured = measuredDraft
        } else {
            measured = DraftInput(text: draftText, attachments: attachments, quote: quotedText,
                                  materials: quotedMaterials, group: conversation.isGroupMode, windowAPI: windowAPI)
                .measure(for: [api])
        }
        let charge = budget > 0 ? min(budget, (measured.payload[windowAPI] ?? 0) + 4) : nil
        let history = historyTokens(in: conversation, hasMedia: attachments.contains(where: \.hasBinaryPayload),
                                    hasBody: measured.hasBody, api: api, selection: historySelection, draftCost: charge, retryReplyID: retryReplyID)
        let payload = measured.payload[api] ?? 0
        tokens += history + payload
        var estimate = pricedEstimate(tokens: tokens, target: effectiveTarget, providers: providers)
        estimate.history = history
        estimate.memory = memoryTokens
        estimate.question = measured.question
        let textTokens = measured.text
        estimate.references = max(0, textTokens - estimate.question)
        estimate.attachments = max(0, payload - textTokens)
        return estimate
    }

    static func pricedEstimate(tokens: Int, target effectiveTarget: ResolvedModelTarget?, providers: [ProviderConfig]) -> Estimate {
        var inputCost: InputCost?
        if let effectiveTarget,
           let provider = providers.first(where: { $0.id == effectiveTarget.providerID }),
           let spec = provider.models.first(where: { $0.id == effectiveTarget.modelID }),
           spec.priceSource != .variableRoute,
           let basePrice = RequestRecord.validPrice(spec.inputPricePerMillion),
           let currency = spec.priceCurrency,
           RequestRecord.currencies.contains(currency) {
            let price = spec.priceSource == .openAIShortContext && tokens > 272_000
                ? RequestRecord.validPrice(spec.longContextInputPricePerMillion) ?? basePrice : basePrice
            let cost = Double(tokens) * price / 1_000_000.0
            inputCost = InputCost(amount: cost, currency: currency)
        }
        return Estimate(inputTokens: tokens, cost: inputCost)
    }
}
