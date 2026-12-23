import Foundation
import FugueCore
import Observation

/// Explicit lifecycle state machine for a `LiveVoiceRuntime` connection.
enum LiveVoicePhase: Equatable, Sendable {
    case idle
    case connecting(generation: UUID)
    case active(generation: UUID)
    case paused(generation: UUID)
    case finishing(generation: UUID)
    case ended

    var isRunning: Bool {
        switch self {
        case .connecting, .active, .paused, .finishing: true
        case .idle, .ended: false
        }
    }

    var isReadyForSpeech: Bool {
        if case .active = self { return true }
        return false
    }

    var isFinishing: Bool {
        if case .finishing = self { return true }
        return false
    }

    var generation: UUID? {
        switch self {
        case .connecting(let id), .active(let id), .paused(let id), .finishing(let id): id
        case .idle, .ended: nil
        }
    }
}

/// Sub-state for push/tap-to-talk manual turns.
enum LiveVoiceManualTurn: Equatable, Sendable {
    case idle
    case preparing
    case recording
    case waiting
}

/// Dedicated 50Hz observable meters slice so waveform updates never invalidate control bars or transcripts.
@MainActor
@Observable
final class LiveVoiceAudioMeters {
    var inputAudioLevel: Double = 0
    var outputAudioLevel: Double = 0

    func reset() {
        inputAudioLevel = 0
        outputAudioLevel = 0
    }
}

/// Observable call-level UI state orthogonal to 50Hz audio levels and line-by-line transcript updates.
@MainActor
@Observable
final class LiveVoiceCallState {
    var phase: LiveVoicePhase = .idle
    var status = ""
    var lastFailure: String?
    var sendingText = false
    var muted = false
    var connectedAt: Date?
    var endedAt: Date?
    private var pausedAt: Date?
    private var pauseDuration: TimeInterval = 0

    func pauseClock(at time: Date = .now) {
        if connectedAt != nil, pausedAt == nil { pausedAt = time }
    }

    func resumeClock(at time: Date = .now) {
        if let pausedAt { pauseDuration += max(0, time.timeIntervalSince(pausedAt)) }
        pausedAt = nil
    }

    var usesTapTurns = false
    var changingTurnMode = false
    var speakerRequiresTapTurns = false
    var manualTurn: LiveVoiceManualTurn = .idle
    var finishedPracticeNormally = false

    var lastBargeInLocalStopMs: Double?
    var interruptedPlaybackCount = 0
    var sentImageFrameCount = 0
    var lastSharedImageThumbnail: Data?
    var activeToolCallLabel: String?
    var executedToolCallCount = 0

    var isRunning: Bool { phase.isRunning }
    var isReadyForSpeech: Bool { phase.isReadyForSpeech }
    var isFinishing: Bool { phase.isFinishing }

    var canStartManualTurn: Bool {
        isReadyForSpeech && usesTapTurns && !sendingText && !changingTurnMode && !muted && manualTurn == .idle
    }

    func updateSpeakerRestriction(_ required: Bool) -> Bool {
        speakerRequiresTapTurns = required
        return required && isReadyForSpeech && !usesTapTurns && !changingTurnMode
    }

    var elapsedCallSeconds: TimeInterval { elapsed(at: .now) }

    func elapsed(at time: Date) -> TimeInterval {
        guard let connectedAt else { return 0 }
        return max(0, (pausedAt ?? endedAt ?? time).timeIntervalSince(connectedAt) - pauseDuration)
    }

    func resetForStart(generation: UUID, tapToTalk: Bool) {
        phase = .connecting(generation: generation)
        connectedAt = nil
        endedAt = nil
        pausedAt = nil
        pauseDuration = 0
        finishedPracticeNormally = false
        lastBargeInLocalStopMs = nil
        lastFailure = nil
        usesTapTurns = tapToTalk
        changingTurnMode = false
        speakerRequiresTapTurns = false
        sendingText = false
        muted = false
        manualTurn = .idle
        interruptedPlaybackCount = 0
        sentImageFrameCount = 0
        lastSharedImageThumbnail = nil
        activeToolCallLabel = nil
        executedToolCallCount = 0
    }

    func markEnded() {
        changingTurnMode = false
        manualTurn = .idle
        activeToolCallLabel = nil
        if connectedAt != nil && endedAt == nil {
            endedAt = Date()
        }
        phase = .ended
    }
}

/// Ordered live transcript store enforcing item count (1,024) and UTF-8 byte (512 KB) ceilings.
@MainActor
@Observable
final class LiveVoiceTranscriptStore {
    static let maximumTranscriptBytes = 512 * 1024
    static let maximumRealtimeItems = 1_024
    static let transcriptLimitMessage = String(localized: "本次通话已达到转写上限。已保留此前的内容，请开始新的通话。")

    var lines: [LiveVoiceLine] = []
    private(set) var incompleteTranscript = false

    @ObservationIgnored private var realtimeItems: [String: (order: Int, startedAt: Date)] = [:]
    @ObservationIgnored private var dirtyIndex: Int?
    @ObservationIgnored private var transcriptBytes = 0
    @ObservationIgnored private var pendingTranscripts = Set<String>()

    var hasPendingTranscripts: Bool { !pendingTranscripts.isEmpty }

    var interruptedTutorLines: Set<UUID> {
        Set(lines.filter { $0.role == .assistant && $0.interrupted }.map(\.id))
    }

    func reset() {
        lines.removeAll()
        incompleteTranscript = false
        realtimeItems.removeAll()
        dirtyIndex = nil
        transcriptBytes = 0
        pendingTranscripts.removeAll()
    }

    func persistChanges(to writer: ConversationVoiceWriter) throws {
        guard let dirtyIndex else { return }
        try writer.save(lines, changedFrom: dirtyIndex)
        self.dirtyIndex = lines.indices.contains(dirtyIndex)
            ? lines[dirtyIndex...].firstIndex(where: { !$0.isFinal })
            : nil
    }

    private func changed(at index: Int) {
        dirtyIndex = min(dirtyIndex ?? index, index)
    }

    func markPending(_ itemID: String) {
        pendingTranscripts.insert(itemID)
    }

    func clearPending(_ itemID: String) {
        pendingTranscripts.remove(itemID)
    }

    func abandonPending() {
        if hasPendingTranscripts { markIncomplete() }
        pendingTranscripts.removeAll()
    }

    func markIncomplete() {
        incompleteTranscript = true
    }

    func rememberItem(_ id: String) throws {
        if realtimeItems[id] == nil {
            guard id.utf8.count <= 512, realtimeItems.count < Self.maximumRealtimeItems else {
                incompleteTranscript = true
                throw ModelTaskError.invalid(Self.transcriptLimitMessage)
            }
            realtimeItems[id] = (realtimeItems.count, Date())
        }
    }

    func transcribe(
        item: String,
        role: MessageRole,
        text: String,
        replaceIfExisting: Bool,
        final: Bool
    ) throws {
        guard !text.isEmpty else { return }
        try rememberItem(item)
        guard let turn = realtimeItems[item] else { return }
        let order = turn.order
        let existing = lines.lastIndex(where: { $0.itemOrder == order })
        let oldBytes = replaceIfExisting ? (existing.map { lines[$0].text.utf8.count } ?? 0) : 0
        let newBytes = transcriptBytes - oldBytes + text.utf8.count
        guard newBytes <= Self.maximumTranscriptBytes else {
            incompleteTranscript = true
            throw ModelTaskError.invalid(Self.transcriptLimitMessage)
        }
        transcriptBytes = newBytes
        if let index = existing {
            changed(at: index)
            if replaceIfExisting {
                lines[index].text = text
            } else {
                lines[index].text += text
            }
            lines[index].isFinal = lines[index].isFinal || final
        } else {
            let index = lines.firstIndex { ($0.itemOrder ?? -1) > order } ?? lines.endIndex
            changed(at: index)
            lines.insert(
                LiveVoiceLine(role: role, text: text, itemOrder: order, startedAt: turn.startedAt, isFinal: final),
                at: index
            )
        }
    }

    @discardableResult
    func finalize(item: String) -> Bool {
        let wasPending = pendingTranscripts.remove(item) != nil
        guard let order = realtimeItems[item]?.order,
              let idx = lines.lastIndex(where: { $0.itemOrder == order }) else {
            return wasPending
        }
        changed(at: idx)
        lines[idx].isFinal = true
        return true
    }

    @discardableResult
    func markInterrupted(item: String?) -> Bool {
        guard let item,
              let order = realtimeItems[item]?.order,
              let idx = lines.lastIndex(where: { $0.itemOrder == order }) else {
            return false
        }
        changed(at: idx)
        lines[idx].interrupted = true
        return true
    }
}
