import AppIntents
import BackgroundTasks
import SwiftData
import Synchronization
import UIKit
import FugueCore

struct ScheduledGroupEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("AI 任务组", table: "TaskGroups"))
    static let defaultQuery = ScheduledGroupQuery()
    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { .init(title: "\(name)") }
}

struct ScheduledGroupQuery: EntityQuery {
    @MainActor func entities(for identifiers: [UUID]) async throws -> [ScheduledGroupEntity] {
        let context = try ScheduledGroupStorage.container().mainContext
        let revealNames = UIApplication.shared.isProtectedDataAvailable && !ShortcutService.isAppLocked()
        return try identifiers.compactMap { id in
            let query = FetchDescriptor<ScheduledTaskGroup>(predicate: #Predicate { $0.id == id })
            guard let group = try context.fetch(query).first, group.enabled else { return nil }
            return ScheduledGroupEntity(id: id, name: revealNames ? group.name : String(localized: "AI 任务组", table: "TaskGroups"))
        }
    }

    @MainActor func suggestedEntities() async throws -> [ScheduledGroupEntity] {
        guard UIApplication.shared.isProtectedDataAvailable, !ShortcutService.isAppLocked() else { return [] }
        let context = try ScheduledGroupStorage.container().mainContext
        let query = FetchDescriptor<ScheduledTaskGroup>(predicate: #Predicate { $0.enabled }, sortBy: [SortDescriptor(\.name)])
        return try context.fetch(query).map { ScheduledGroupEntity(id: $0.id, name: $0.name) }
    }
}

struct RunScheduledGroupIntent: AppIntent {
    static let title = LocalizedStringResource("运行任务组", table: "TaskGroups")
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: .init("AI 任务组", table: "TaskGroups")) var group: ScheduledGroupEntity

    @MainActor func perform() async throws -> some IntentResult {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            try await runWithExtendedTime()
            return .result()
        }
        #endif
        try await runGroup()
        return .result()
    }

    @MainActor private func runGroup(progress: Progress? = nil) async throws {
        let context = try ScheduledGroupStorage.container().mainContext
        let approved = try ScheduledGroupStorage.group(group.id, in: context)
        try await ScheduledGroupRunner.shared.run(approved, in: context, progress: progress)
    }
}

#if compiler(>=6.4)
@available(iOS 27.0, *)
extension RunScheduledGroupIntent: LongRunningIntent {
    fileprivate func runWithExtendedTime() async throws {
        let started = Mutex(false)
        do {
            try await performBackgroundTask { @Sendable in
                started.withLock { $0 = true }
                try await runGroup(progress: progress)
            }
        } catch {
            // If the OS declines the extension, a short group can still finish in the usual time.
            // Once the operation has started, propagate its result without submitting it twice.
            guard !started.withLock({ $0 }), let scheduling = error as? BGTaskScheduler.Error,
                  [.unavailable, .tooManyPendingTaskRequests, .immediateRunIneligible].contains(scheduling.code)
            else { throw error }
            try Task.checkCancellation()
            try await runGroup()
        }
    }
}
#endif
