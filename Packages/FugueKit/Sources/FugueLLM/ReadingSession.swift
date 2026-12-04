import Foundation
import FugueCore
import Observation

/// Extension-safe execution. It shares protocol adapters and metric definitions with the main chat runtime,
/// but writes atomic receipts instead of opening the main app's SwiftData database.
@MainActor @Observable
public final class ReadingSession {
    public var receipt: ExternalRunReceipt?
    public var isRunning = false
    public var saveError: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timedOut = false
    @ObservationIgnored private let stream: @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    @ObservationIgnored private var persist: ((ExternalRunReceipt) throws -> Void)?

    public init(stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> = { LLMTransportRuntime.shared.streamChat($0) }) {
        self.stream = stream
    }

    public func start(
        entry: SharedModelEntry,
        request: LLMChatRequest,
        title: String,
        displayPrompt: String? = nil,
        timeout: Duration = .seconds(45),
        persist: @escaping (ExternalRunReceipt) throws -> Void
    ) {
        guard !isRunning else { return }
        self.persist = persist
        saveError = nil
        timedOut = false
        receipt = ExternalRunReceipt(
            target: entry.target,
            title: title,
            prompt: displayPrompt ?? request.messages.first?.content ?? "",
            attachments: request.messages.first?.attachments.isEmpty == false ? request.messages.first?.attachments : nil
        )
        isRunning = true
        task = Task { await execute(entry: entry, request: request, timeout: timeout) }
    }

    public func cancel() { task?.cancel() }
    public func wait() async { await task?.value }

    public func retrySave() {
        guard let receipt else { return }
        do { try persist?(receipt); saveError = nil }
        catch { saveError = error.localizedDescription }
    }

    private func execute(entry: SharedModelEntry, request: LLMChatRequest, timeout: Duration) async {
        guard let initial = receipt else { isRunning = false; return }
        var record = RequestRecordSnapshot(
            target: entry.target,
            spec: entry.spec,
            conversationID: initial.id,
            messageID: initial.answerMessageID,
            kind: .sharedReading
        )
        var start = ContinuousClock.now
        var remainingOutputBytes = 1_000_000
        var lastSave = start
        let deadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.timedOut = true
            self?.task?.cancel()
        }
        defer { deadlineTask.cancel(); isRunning = false; task = nil }
        do {
            receipt?.records = [record]
            try saveCurrent(record)
            try Task.checkCancellation()
            for try await event in stream(request) {
                try Task.checkCancellation()
                let ms = Self.milliseconds(start.duration(to: .now))
                switch event {
                case .retrying(let status):
                    record.httpStatus = status
                    record.finish(.failed, elapsedMs: ms)
                    try saveCurrent(record)
                    let next = RequestRecordSnapshot(
                        target: entry.target,
                        spec: entry.spec,
                        conversationID: initial.id,
                        messageID: initial.answerMessageID,
                        kind: .sharedReading,
                        operationID: record.operationID,
                        attempt: record.attempt + 1
                    )
                    record = next
                    receipt?.records.append(record)
                    start = .now
                case .nonStreamingResponse: record.isStreamed = false
                case .contentDelta(let delta), .reasoningDelta(let delta):
                    let reasoning: Bool
                    if case .reasoningDelta = event { reasoning = true } else { reasoning = false }
                    var prefix = delta.utf8.prefix(remainingOutputBytes)
                    // A partial UTF-8 scalar must never enter the saved reply.
                    while !prefix.isEmpty, String(bytes: prefix, encoding: .utf8) == nil { prefix = prefix.dropLast() }
                    if !prefix.isEmpty {
                        record.observeOutput(reasoning: reasoning, elapsedMs: ms)
                        let text = String(decoding: prefix, as: UTF8.self)
                        if reasoning { receipt?.reasoning += text } else { receipt?.answer += text }
                        remainingOutputBytes -= prefix.count
                    }
                    guard prefix.endIndex == delta.utf8.endIndex else {
                        throw LLMError.apiError(String(localized: "回复过长，已停止并保留收到的内容。"))
                    }
                case .usage, .cacheUsage, .providerCost: record.observe(event, elapsedMs: ms)
                case .attachmentDelta, .toolCall, .thinkingBlock, .responsesToolOutput, .groundingSource: break
                case .finished(let reason): receipt?.finishReason = reason.rawValue
                case .done: break
                }
                if lastSave.duration(to: .now) >= .milliseconds(500) {
                    try saveCurrent(record)
                    lastSave = .now
                }
            }
            try Task.checkCancellation()
            guard receipt?.answer.isEmpty == false else { throw LLMError.emptyResponse }
            record.finish(
                receipt?.finishReason == nil ? .succeeded : .incomplete,
                elapsedMs: Self.milliseconds(start.duration(to: .now))
            )
        } catch {
            let cancelled = error is CancellationError || (error as NSError).code == NSURLErrorCancelled
            record.finish(
                timedOut ? .interrupted : (cancelled ? .cancelled : .failed),
                elapsedMs: Self.milliseconds(start.duration(to: .now))
            )
            if case LLMError.httpError(let status, _) = error { record.httpStatus = status }
            receipt?.error = timedOut ? SystemEntryError.timeout.localizedDescription
                : (cancelled ? String(localized: "已停止生成") : error.localizedDescription)
        }
        receipt?.isRunning = false
        do { try saveCurrent(record) } catch { saveError = error.localizedDescription }
    }

    private func saveCurrent(_ record: RequestRecordSnapshot) throws {
        guard var value = receipt else { return }
        if let index = value.records.indices.last { value.records[index] = record }
        value.updatedAt = Date()
        receipt = value
        try persist?(value)
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
