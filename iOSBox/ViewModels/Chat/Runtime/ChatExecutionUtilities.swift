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
}
