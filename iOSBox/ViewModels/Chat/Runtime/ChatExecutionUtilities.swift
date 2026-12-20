import Foundation
import FugueCore
import SwiftData

/// Result of attempting to send a user message. Callers should only clear the
/// composer when the outcome is `.sent`, so user input is never silently lost.
enum SendOutcome: Equatable, Sendable {
    case sent
    case emptyInput
    case busy
    case noAvailableModel
    case invalidSearch
    case originalQuestionUnavailable
    case saveFailed
}

/// Shared pure utilities used across chat execution, jobs, and persistence layers.
enum ChatExecutionUtilities {
    @MainActor
    static func isAlive(_ model: some PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000) + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    @MainActor
    static func outcomeStatus(of message: ChatMessage) -> RequestStatus {
        guard isAlive(message) else { return .interrupted }
        if let status = message.latestRequest?.status, status != .succeeded { return status }
        guard message.errorMessage == nil else { return .failed }
        return message.latestRequest?.status == .succeeded || !message.content.isEmpty || !message.attachments.isEmpty ? .succeeded : .failed
    }

    /// Streams a background utility LLM request (summary, title, friend memory) while recording a
    /// `RequestRecord` attempt ledger entry and handling retries, cancellation, and error mapping.
    @MainActor
    static func collectLedgeredStream<Result>(
        request: LLMChatRequest,
        target: ResolvedModelTarget,
        spec: ModelSpec?,
        conversationID: UUID,
        messageID: UUID,
        kind: RequestKind,
        ledgerContext: ModelContext?,
        requireLedgerPersistence: Bool = false,
        maxBytes: Int? = nil,
        revalidateAfterStream: Bool = false,
        allowAbnormalNonEmpty: Bool = false,
        preserveRawText: Bool = false,
        minimumElapsedMs: Int = 0,
        rejectToolCalls: Bool = true,
        stream: @escaping @Sendable (LLMChatRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>,
        parse: (String) -> Result?
    ) async throws -> Result? {
        defer {
            if let ledgerContext, ledgerContext.hasChanges {
                try? ledgerContext.save()
            }
        }

        var record: RequestRecord?
        var started = ContinuousClock.now
        var collected = ""
        var abnormalFinish = false

        do {
            try Task.checkCancellation()
            try request.validateBeforeSending?()
            if let ledgerContext {
                let created = RequestRecord(
                    target: target,
                    spec: spec,
                    conversationID: conversationID,
                    messageID: messageID,
                    kind: kind
                )
                ledgerContext.insert(created)
                if allowAbnormalNonEmpty {
                    record = created
                } else {
                    do {
                        try ledgerContext.save()
                        record = created
                    } catch {
                        ledgerContext.delete(created)
                        if requireLedgerPersistence {
                            return nil
                        }
                    }
                }
            }
            started = ContinuousClock.now
            for try await event in stream(request) {
                try Task.checkCancellation()
                let elapsed = max(minimumElapsedMs, milliseconds(started.duration(to: .now)))
                record?.observe(event, elapsedMs: elapsed)
                switch event {
                case .retrying(let status):
                    if let ledgerContext, let current = record {
                        let retried = current.startRetry(
                            after: status,
                            elapsedMs: elapsed,
                            target: target,
                            spec: spec,
                            in: ledgerContext
                        )
                        record = retried
                        if !allowAbnormalNonEmpty {
                            if requireLedgerPersistence {
                                try ledgerContext.save()
                            } else {
                                try? ledgerContext.save()
                            }
                        }
                    }
                    started = .now
                    collected = ""
                    abnormalFinish = false
                case .contentDelta(let delta):
                    if let maxBytes {
                        guard collected.utf8.count + delta.utf8.count <= maxBytes else {
                            throw LLMError.interruptedStream
                        }
                    }
                    collected += delta
                case .finished:
                    abnormalFinish = true
                case .toolCall:
                    if rejectToolCalls {
                        throw LLMError.unavailableTool
                    }
                default:
                    break
                }
            }
            try Task.checkCancellation()
            if revalidateAfterStream {
                try request.validateBeforeSending?()
            }
        } catch {
            if let record {
                let elapsed = max(minimumElapsedMs, milliseconds(started.duration(to: .now)))
                if Task.isCancelled || isCancellation(error) {
                    record.finish(.cancelled, elapsedMs: elapsed)
                } else {
                    if case LLMError.httpError(let status, _) = error {
                        record.httpStatus = status
                    }
                    if record.status == .running || !allowAbnormalNonEmpty {
                        record.finish(abnormalFinish && allowAbnormalNonEmpty ? .incomplete : .failed, elapsedMs: elapsed)
                    }
                }
            }
            throw error
        }

        let totalMs = max(minimumElapsedMs, milliseconds(started.duration(to: .now)))
        let cleaned = collected.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: Result?
        let status: RequestStatus
        if allowAbnormalNonEmpty {
            parsed = cleaned.isEmpty ? nil : parse(preserveRawText ? collected : cleaned)
            status = parsed == nil ? (abnormalFinish ? .incomplete : .failed) : .succeeded
        } else {
            parsed = abnormalFinish ? nil : parse(preserveRawText ? collected : cleaned)
            status = abnormalFinish ? .incomplete : (parsed == nil ? .failed : .succeeded)
        }
        record?.finish(status, elapsedMs: totalMs)
        return parsed
    }
}
