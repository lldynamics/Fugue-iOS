import Foundation
import SwiftData
import FugueCore

/// Membership is carried by conversations, so restoring a subset restores a
/// usable workspace. Model configuration is a reference, never credentials.
struct ChatProject: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var instruction = ""
    var notes = ""
    var defaultModelID = ""
    var bookIDs: [UUID] = []
    var archived: Bool?
    var paused: Bool?
    var spendingLimit: Double?
    var currency: String?
    var tasks: [ProjectTask]?
    var revision = UUID()
    var modifiedAt: TimeInterval = 0

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 80 &&
        (tasks?.count ?? 0) <= 500 && Set((tasks ?? []).map(\.id)).count == (tasks?.count ?? 0) &&
        (tasks ?? []).allSatisfy { !$0.title.isEmpty && $0.title.count <= 500 } &&
        (spendingLimit.map { $0.isFinite && $0 >= 0 } ?? true) &&
        instruction.count <= 4000 && notes.count <= 8000 &&
        bookIDs.count <= 12 && Set(bookIDs).count == bookIDs.count && modifiedAt.isFinite
    }

    /// Restoring an older chat or editing an unrelated option must not roll
    /// back the project's notes. Keep local membership if two projects conflict.
    static func merged(_ local: Self?, _ incoming: Self?) -> Self? {
        guard let local else { return incoming?.isValid == true ? incoming : nil }
        guard let incoming, incoming.id == local.id, incoming.isValid else { return local }
        return !local.isValid || incoming.isNewer(than: local) ? incoming : local
    }

    struct Group: Identifiable {
        var project: ChatProject
        var members: [Conversation]
        var id: UUID { project.id }
    }

    /// Preserve the query's recency order for both projects and their conversations.
    @MainActor
    static func groups(in chats: [Conversation], stored: [WorkspaceRecord] = []) -> [Group] {
        var positions = [UUID: Int]()
        var groups = [Group]()
        for chat in chats where !chat.isDeleted {
            guard let project = chat.assistanceSettings.project, project.isValid else { continue }
            if let i = positions[project.id] {
                if project.isNewer(than: groups[i].project) { groups[i].project = project }
                groups[i].members.append(chat)
            } else {
                positions[project.id] = groups.count
                groups.append(Group(project: project, members: [chat]))
            }
        }
        for item in stored {
            guard let project = item.project else { continue }
            if let i = positions[project.id] {
                if project.isNewer(than: groups[i].project) { groups[i].project = project }
            } else {
                positions[project.id] = groups.count
                groups.append(.init(project: project, members: []))
            }
        }
        return groups
    }

    @MainActor
    static func profiles(in chats: [Conversation]) -> [Self] { groups(in: chats).map(\.project) }

    @MainActor
    static func current(id: UUID, in context: ModelContext) throws -> Self? {
        let stored = try WorkspaceRecord.find(id, in: context)
        let chats = try context.fetch(FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.assistanceSettingsData != nil }
        ))
        return groups(in: chats, stored: [stored].compactMap { $0 }).first { $0.id == id }?.project
    }

    var allowsNewChat: Bool { archived != true && paused != true }

    private func isNewer(than other: Self) -> Bool {
        modifiedAt == other.modifiedAt ? revision.uuidString > other.revision.uuidString : modifiedAt > other.modifiedAt
    }

    @MainActor
    func makeChat(providers: [ProviderConfig], books: [BookVolume]) throws -> Conversation {
        guard allowsNewChat else {
            throw ModelTaskError.invalid(String(localized: "项目已暂停或归档，请先在项目设置中恢复。"))
        }
        guard isValid else {
            throw ModelTaskError.invalid(String(localized: "项目资料已变更，请检查所选书目。"))
        }
        let availableBookIDs = Set(books.map(\.id))
        let localBookIDs = bookIDs.filter { availableBookIDs.contains($0) }
        let target: ResolvedModelTarget?
        if defaultModelID.isEmpty {
            target = AppPreferences.shared.initialTarget(from: ProviderConfig.readyTargets(in: providers))
        } else {
            guard let option = TaskModel.options(providers).first(where: { $0.id == defaultModelID }) else {
                throw ModelTaskError.invalid(String(localized: "项目模型不可用，请先调整项目设置。"))
            }
            target = option.provider.makeTarget(for: option.spec)
        }
        let chat = Conversation(systemPrompt: instruction, primaryTarget: target)
        chat.folderTag = name
        var settings = AssistanceSettings()
        settings.project = self
        settings.usePersonalMemory = false
        settings.scopedMemoryIDs = []
        settings.knowledgeVolumeIDs = localBookIDs
        chat.assistanceSettings = settings
        return chat
    }

    /// Changes to defaults never silently change what an existing conversation sends.
    @MainActor
    func save(replacing original: Self?, in chats: [Conversation], context: ModelContext,
              providers: [ProviderConfig], books: [BookVolume], startChat: Bool) throws -> Conversation? {
        let record = try WorkspaceRecord.find(id, in: context)
        guard record == nil || record?.project != nil else { throw ChatMaterial.Failure.changed }
        let group = Self.groups(in: chats, stored: [record].compactMap { $0 }).first { $0.id == id }
        guard PersistenceController.canCommitUserData(in: context), isValid, group?.project == original else {
            throw ChatMaterial.Failure.changed
        }
        var next = self
        next.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if self != original {
            next.revision = UUID()
            next.modifiedAt = max(Date.now.timeIntervalSince1970, modifiedAt.nextUp)
            guard next.modifiedAt.isFinite else { throw ChatMaterial.Failure.changed }
        }
        let newChat = startChat ? try next.makeChat(providers: providers, books: books) : nil
        let members = group?.members ?? []
        guard original == nil || newChat != nil || !members.isEmpty || record != nil else { throw ChatMaterial.Failure.changed }
        if context.hasChanges { try context.save() }
        let encoded = try JSONEncoder().encode(next)
        do {
            if self != original {
                for member in members {
                    if member.folderTag == member.assistanceSettings.project?.name {
                        member.setFolderTag(next.name)
                    }
                    member.assistanceSettings.project = next
                }
            }
            if let record { record.data = encoded; record.updated = .now }
            else { context.insert(WorkspaceRecord(id: next.id, kind: .project, data: encoded)) }
            if let newChat { context.insert(newChat) }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        return newChat
    }
}

extension Conversation {
    var canJoinProject: Bool {
        guard !isDeleted, modeRaw == "single", !isArenaMode else { return false }
        let settings = assistanceSettings
        return settings.project == nil && !settings.isGroupMode && settings.bookFriend == nil &&
            settings.privatePersona == nil && settings.studyCheckpoint == nil
    }
}
