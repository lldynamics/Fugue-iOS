import Foundation
import SwiftData

/// The learner's own plan, stored with the conversation that contains their attempts.
struct StudyCheckpoint: Codable, Equatable, Identifiable {
    static let maximumFieldLength = 2_000
    var goal = ""
    var stickingPoint = ""
    var nextQuestion = ""
    var revision = UUID()
    var editedAt: TimeInterval = 0
    var id: UUID { revision }

    var exercise: String {
        if !nextQuestion.isEmpty { return nextQuestion }
        if !stickingPoint.isEmpty {
            return String(localized: "关于「\(stickingPoint)」，你已经想通了哪一步？试着说说接下来会怎么做。")
        }
        return String(localized: "围绕「\(goal)」，举一个具体例子，用自己的话解释你会怎么做。")
    }

    var normalized: Self {
        var copy = self
        copy.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.stickingPoint = stickingPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.nextQuestion = nextQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    var isTooLong: Bool { [goal, stickingPoint, nextQuestion].contains { $0.count > Self.maximumFieldLength } }

    func tutoringPrompt(base: String) -> String {
        let instructions = """
        Tutor the learner in their language. Use their stated goal, difficulty and practice question below as context for their answer. Give one focused hint or follow-up at a time and let them try again.
        Goal: \(goal)
        Difficulty: \(stickingPoint)
        Practice question: \(exercise)
        """
        return base.isEmpty ? instructions : base + "\n\n" + instructions
    }

    /// An older backup may predate study plans. An unrelated chat edit must not undo a newer checkpoint.
    static func newest(_ local: Self?, _ incoming: Self?) -> Self? {
        guard let local, let incoming else { return local ?? incoming }
        return (local.editedAt, local.revision.uuidString) >= (incoming.editedAt, incoming.revision.uuidString) ? local : incoming
    }

    @MainActor
    static func active(in context: ModelContext) throws -> Conversation? {
        var request = FetchDescriptor<Conversation>(predicate: #Predicate { $0.modeRaw == "study" },
                                                   sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    @MainActor
    func start(in context: ModelContext, makeChat: () -> Conversation) throws -> Conversation {
        guard try Self.active(in: context) == nil else { throw Changed() }
        let chat = makeChat()
        chat.title = String(localized: "接着学")
        context.insert(chat)
        do { try save(to: chat, replacing: nil, in: context) }
        catch { context.delete(chat); throw error }
        return chat
    }

    @MainActor
    func save(to chat: Conversation, replacing original: Self?, in context: ModelContext) throws {
        var next = normalized
        guard !next.goal.isEmpty, !next.isTooLong, PersistenceController.canCommitUserData(in: context) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard chat.modelContext === context, !chat.isDeleted,
              chat.assistanceSettings.studyCheckpoint == original else { throw Changed() }
        if next == original { return }
        let previous = (chat.assistanceSettingsData, chat.modeRaw, chat.updatedAt)
        next.revision = UUID()
        next.editedAt = max(Date.now.timeIntervalSince1970, (original?.editedAt ?? 0).nextUp)
        chat.assistanceSettings.studyCheckpoint = next
        chat.updatedAt = max(chat.updatedAt, Date.now)
        do {
            try context.save()
        } catch {
            (chat.assistanceSettingsData, chat.modeRaw, chat.updatedAt) = previous
            throw error
        }
        WebDAVAutoSyncCoordinator.shared.markWorkspaceChanged(in: context)
    }

    private struct Changed: LocalizedError {
        var errorDescription: String? { String(localized: "学习进度已更改，请重新打开后编辑。") }
    }
}
