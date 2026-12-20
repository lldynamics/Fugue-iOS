import Foundation
import FugueCore
import SwiftData
import SwiftUI
import UIKit

/// Buffered telemetry accumulated in memory during token streaming so `@Model RequestRecord` is
/// mutated only at request start, retry, low-frequency checkpoint, and completion.
struct PendingRequestMetrics: Sendable {
    var firstReasoningMs: Int?
    var firstContentMs: Int?
    var lastOutputMs: Int?
    var outputChunkCount: Int = 0
    var isStreamed: Bool = true
    var receivedOutput: Bool = false
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var cacheWriteTokens: Int?
    var reportedCostUSD: Double?
    var httpStatus: Int?
    var finishReason: LLMFinishReason?

    private mutating func recordOutput(reasoning: Bool, elapsedMs: Int) {
        receivedOutput = true
        if reasoning {
            if firstReasoningMs == nil { firstReasoningMs = elapsedMs }
        } else if firstContentMs == nil {
            firstContentMs = elapsedMs
        }
        lastOutputMs = elapsedMs
        outputChunkCount += 1
    }

    mutating func observe(_ event: LLMStreamEvent, elapsedMs: Int) {
        switch event {
        case .nonStreamingResponse: isStreamed = false
        case .reasoningDelta(let s) where !s.isEmpty: recordOutput(reasoning: true, elapsedMs: elapsedMs)
        case .contentDelta(let s) where !s.isEmpty: recordOutput(reasoning: false, elapsedMs: elapsedMs)
        case .attachmentDelta: recordOutput(reasoning: false, elapsedMs: elapsedMs)
        case .toolCall: receivedOutput = true
        case .usage(let prompt, let completion):
            if let prompt = LLMUsage.valid(prompt) { promptTokens = prompt }
            if let completion = LLMUsage.valid(completion) { completionTokens = completion }
        case .cacheUsage(let read, let write):
            if let read = LLMUsage.valid(read) { cachedTokens = read }
            if let write = LLMUsage.valid(write) { cacheWriteTokens = write }
        case .providerCost(let usd):
            if let validUSD = PricingValidation.validPrice(usd) { reportedCostUSD = validUSD }
        case .finished(let reason): finishReason = reason
        default: break
        }
    }
}

/// Keeps the open paragraph so a separator or a formula can span network chunks.
struct StreamingMathParagraphs {
    private var openParagraph = Data()
    private var previousWasLF = false

    init(initialText: String = "") {
        let start = initialText.range(of: "\n\n", options: .backwards)?.upperBound ?? initialText.startIndex
        let tail = initialText[start...]
        openParagraph.append(contentsOf: tail.utf8)
        previousWasLF = tail.utf8.last == 10
    }

    mutating func append(_ delta: String, prewarm: (String) -> Void) {
        for byte in delta.utf8 {
            openParagraph.append(byte)
            if byte == 10 && previousWasLF {
                if openParagraph.contains(36) || openParagraph.contains(92) {
                    let text = String(decoding: openParagraph, as: UTF8.self)
                    if text.contains("$") || text.contains("\\(") { prewarm(text) }
                }
                openParagraph.removeAll(keepingCapacity: true)
                previousWasLF = false
            } else {
                previousWasLF = byte == 10
            }
        }
    }
}

/// Per-message `@Observable` streaming buffer isolating 30-60 Hz token updates from SwiftData
/// `@Model` instances. Incoming deltas mutate plain Swift staging strings and coalesce UI refreshes
/// to ~28ms (~35Hz) while writing SwiftData checkpoints only every 4 seconds or on backgrounding.
@MainActor
@Observable
final class StreamingSlotState {
    let messageID: UUID
    let conversationID: UUID

    private(set) var liveContent: String
    private(set) var liveReasoning: String
    private(set) var liveToolCalls: [ToolCallRecord]
    private(set) var thinkingDurationMs: Int?
    private(set) var isStreaming: Bool = true
    private(set) var framePublishCount: Int = 0
    private(set) var checkpointSaveCount: Int = 0

    @ObservationIgnored private var stagedContent: String
    @ObservationIgnored private var stagedReasoning: String
    @ObservationIgnored private var stagedThinkingDurationMs: Int?
    @ObservationIgnored private var mathParagraphs: StreamingMathParagraphs
    @ObservationIgnored private var lastPublishedAt: ContinuousClock.Instant
    @ObservationIgnored private var lastCheckpointAt: ContinuousClock.Instant
    @ObservationIgnored private var dirtyForCheckpoint: Bool = false
    @ObservationIgnored private var dirtyForUI: Bool = false
    @ObservationIgnored private var lastDeltaWasReasoning: Bool = false
    @ObservationIgnored private var coalesceTask: Task<Void, Never>?
    @ObservationIgnored private var checkpointHandler: (@MainActor (String, String, Int?) throws -> Void)?
    @ObservationIgnored private var liveActivityHandler: (@MainActor (String, Bool) -> Void)?
    @ObservationIgnored private var backgroundObserver: NotificationObserverToken?

    @ObservationIgnored var frameBudget: Duration
    @ObservationIgnored var checkpointInterval: Duration

    init(
        messageID: UUID,
        conversationID: UUID,
        initialContent: String = "",
        initialReasoning: String = "",
        initialThinkingDurationMs: Int? = nil,
        initialToolCalls: [ToolCallRecord] = [],
        frameBudget: Duration = .milliseconds(28),
        checkpointInterval: Duration = .seconds(4),
        checkpointHandler: (@MainActor (String, String, Int?) throws -> Void)? = nil,
        liveActivityHandler: (@MainActor (String, Bool) -> Void)? = nil
    ) {
        self.messageID = messageID
        self.conversationID = conversationID
        self.liveContent = initialContent
        self.liveReasoning = initialReasoning
        self.liveToolCalls = initialToolCalls
        self.thinkingDurationMs = initialThinkingDurationMs
        self.stagedContent = initialContent
        self.mathParagraphs = StreamingMathParagraphs(initialText: initialContent)
        self.stagedReasoning = initialReasoning
        self.stagedThinkingDurationMs = initialThinkingDurationMs
        self.frameBudget = frameBudget
        self.checkpointInterval = checkpointInterval
        self.checkpointHandler = checkpointHandler
        self.liveActivityHandler = liveActivityHandler
        let now = ContinuousClock.now
        self.lastPublishedAt = now - frameBudget
        self.lastCheckpointAt = now
        self.backgroundObserver = NotificationObserverToken(
            name: UIApplication.didEnterBackgroundNotification,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming else { return }
                self.persistCheckpointIfDirty(force: true)
            }
        }
    }

    var currentStagedContent: String { stagedContent }
    var currentStagedReasoning: String { stagedReasoning }
    private var isCurrentlyReasoning: Bool {
        lastDeltaWasReasoning || (stagedContent.isEmpty && !stagedReasoning.isEmpty)
    }

    private func cancelCoalesceTask() {
        coalesceTask?.cancel()
        coalesceTask = nil
    }

    private func finishStreamingObserver() {
        isStreaming = false
        backgroundObserver?.invalidate()
        backgroundObserver = nil
    }

    func configureHandlers(
        checkpointHandler: (@MainActor (String, String, Int?) throws -> Void)?,
        liveActivityHandler: (@MainActor (String, Bool) -> Void)? = nil
    ) {
        self.checkpointHandler = checkpointHandler
        self.liveActivityHandler = liveActivityHandler
    }

    /// Appends streamed reasoning tokens purely in memory without touching SwiftData `@Model`.
    func appendReasoning(_ delta: String) {
        guard !delta.isEmpty else { return }
        stagedReasoning.append(delta)
        dirtyForCheckpoint = true
        dirtyForUI = true
        lastDeltaWasReasoning = true
        scheduleFramePublish(isReasoning: true)
    }

    /// Appends streamed body tokens purely in memory without touching SwiftData `@Model`.
    func appendContent(_ delta: String, thinkingDurationMs: Int? = nil) {
        guard !delta.isEmpty else { return }
        if let thinkingDurationMs, stagedThinkingDurationMs == nil {
            stagedThinkingDurationMs = thinkingDurationMs
        }
        stagedContent.append(delta)
        dirtyForCheckpoint = true
        dirtyForUI = true
        lastDeltaWasReasoning = false
        mathParagraphs.append(delta) { paragraph in
            let baseSize = UIFont.preferredFont(forTextStyle: .body).pointSize * AppPreferences.shared.fontScale
            MathRenderer.prewarmAsync(
                in: paragraph,
                fontSize: baseSize,
                displayFontSize: max(15, baseSize * 1.12),
                colorScheme: UITraitCollection.current.userInterfaceStyle == .dark ? .dark : .light
            )
        }
        scheduleFramePublish(isReasoning: false)
    }

    func setThinkingDurationIfNeeded(_ durationMs: Int) {
        guard stagedThinkingDurationMs == nil else { return }
        stagedThinkingDurationMs = durationMs
        if thinkingDurationMs == nil {
            thinkingDurationMs = durationMs
        }
    }

    func beginToolRound(entries: [ToolCallRecord]) {
        guard !entries.isEmpty else { return }
        for entry in entries {
            if let index = liveToolCalls.firstIndex(where: { $0.id == entry.id }) {
                liveToolCalls[index] = entry
            } else {
                liveToolCalls.append(entry)
            }
        }
    }

    func updateToolCall(id: String, _ mutate: (inout ToolCallRecord) -> Void) {
        guard let index = liveToolCalls.firstIndex(where: { $0.id == id }) else { return }
        mutate(&liveToolCalls[index])
    }

    func upsertToolCall(_ record: ToolCallRecord) {
        if let index = liveToolCalls.firstIndex(where: { $0.id == record.id }) {
            liveToolCalls[index] = record
        } else {
            liveToolCalls.append(record)
        }
    }

    func resetForRetry(
        initialContent: String = "",
        initialReasoning: String = "",
        initialThinkingDurationMs: Int? = nil,
        initialToolCalls: [ToolCallRecord]? = nil
    ) {
        cancelCoalesceTask()
        stagedContent = initialContent
        stagedReasoning = initialReasoning
        stagedThinkingDurationMs = initialThinkingDurationMs
        mathParagraphs = StreamingMathParagraphs(initialText: initialContent)
        liveContent = initialContent
        liveReasoning = initialReasoning
        if let initialToolCalls {
            liveToolCalls = initialToolCalls
        }
        thinkingDurationMs = initialThinkingDurationMs
        dirtyForCheckpoint = false
        dirtyForUI = false
        lastDeltaWasReasoning = false
        lastCheckpointAt = .now
    }

    func updateContentDirectly(_ content: String) {
        stagedContent = content
        mathParagraphs = StreamingMathParagraphs(initialText: content)
        liveContent = content
        dirtyForCheckpoint = true
        dirtyForUI = false
        lastDeltaWasReasoning = false
    }

    /// Publishes staged strings immediately to SwiftUI and writes a SwiftData checkpoint only when
    /// the 4-second checkpoint window or `force == true` is reached.
    func flushFrame(forceCheckpoint: Bool = false) {
        cancelCoalesceTask()
        publishStagedToUI(isReasoning: isCurrentlyReasoning)
        persistCheckpointIfDirty(force: forceCheckpoint)
    }

    func complete(finalContent: String? = nil, finalReasoning: String? = nil, thinkingDurationMs: Int? = nil) {
        cancelCoalesceTask()
        if finalContent.map({ $0 != stagedContent }) == true || finalReasoning.map({ $0 != stagedReasoning }) == true ||
            thinkingDurationMs.map({ $0 != stagedThinkingDurationMs }) == true { dirtyForCheckpoint = true }
        if let finalContent { stagedContent = finalContent }
        if let finalReasoning { stagedReasoning = finalReasoning }
        if let thinkingDurationMs { stagedThinkingDurationMs = thinkingDurationMs }
        liveContent = stagedContent
        liveReasoning = stagedReasoning
        if let stagedThinkingDurationMs { self.thinkingDurationMs = stagedThinkingDurationMs }
        dirtyForUI = false
        lastDeltaWasReasoning = false
        finishStreamingObserver()
        persistCheckpointIfDirty(force: true)
    }

    func cancelAndDetach() {
        cancelCoalesceTask()
        finishStreamingObserver()
    }

    private var effectiveFrameBudget: Duration {
        stagedContent.utf8.count > 8_192 ? max(frameBudget, .milliseconds(48)) : frameBudget
    }

    private func scheduleFramePublish(isReasoning: Bool) {
        let now = ContinuousClock.now
        let elapsed = lastPublishedAt.duration(to: now)
        let budget = effectiveFrameBudget
        if elapsed >= budget && coalesceTask == nil {
            publishStagedToUI(isReasoning: isReasoning)
            persistCheckpointIfDirty(force: false)
            return
        }
        guard coalesceTask == nil else { return }
        let remaining = max(.milliseconds(4), budget - elapsed)
        coalesceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: remaining) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.coalesceTask = nil
            self.publishStagedToUI(isReasoning: self.isCurrentlyReasoning)
            self.persistCheckpointIfDirty(force: false)
        }
    }

    private func publishStagedToUI(isReasoning: Bool) {
        // A checkpoint retry may have no new tokens to display.
        guard dirtyForUI || thinkingDurationMs != stagedThinkingDurationMs else { return }
        dirtyForUI = false
        liveContent = stagedContent
        liveReasoning = stagedReasoning
        thinkingDurationMs = stagedThinkingDurationMs
        lastPublishedAt = .now
        framePublishCount += 1
        liveActivityHandler?(stagedContent, isReasoning)
    }

    func persistCheckpointIfDirty(force: Bool) {
        guard dirtyForCheckpoint else { return }
        let now = ContinuousClock.now
        guard force || lastCheckpointAt.duration(to: now) >= checkpointInterval else { return }
        guard let checkpointHandler else { return }
        lastCheckpointAt = now // Rate-limit failed attempts too.
        do {
            try checkpointHandler(stagedContent, stagedReasoning, stagedThinkingDurationMs)
            dirtyForCheckpoint = false
            checkpointSaveCount += 1
        } catch {
            // Keep the staged output dirty for the next checkpoint or final commit.
            // Only a failed final commit should interrupt the user.
        }
    }

}
