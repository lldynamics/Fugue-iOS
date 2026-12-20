import Foundation
import FugueCore
import Observation
import os
import UIKit

/// Persist restrictions and model choice, never prior consent or external tool activation.
struct DraftTurnScope: Codable, Equatable {
    let budget: TurnBudget?
    let history: TurnHistorySelection?
    let omitMemory: Bool
    let omitKnowledge: Bool
    let target: ResolvedModelTarget?
    let retryReplyID: UUID?
    let memoryIDs: [UUID]?

    init?(_ options: ComposerRequestOptions) {
        budget = options.budget
        guard budget != nil || options.historySelection != nil || options.omitMemory || options.omitKnowledge ||
            options.temporaryTarget != nil || options.retryReplyID != nil || options.retryMemoryIDs != nil else { return nil }
        history = options.historySelection
        omitMemory = options.omitMemory
        omitKnowledge = options.omitKnowledge
        target = options.temporaryTarget
        retryReplyID = options.retryReplyID
        memoryIDs = options.retryMemoryIDs
    }

    var options: ComposerRequestOptions {
        .init(budget: budget, retryReplyID: retryReplyID, retryMemoryIDs: memoryIDs, historySelection: history,
              omitMemory: omitMemory, omitKnowledge: omitKnowledge, temporaryTarget: target)
    }
}

struct ChatDraft: Codable, Equatable {
    var scope: DraftTurnScope?
    var text = ""
    var attachments: [MessageAttachment] = []
    var quotedText: String?
    var quoteOrigin: QuoteOrigin?
    // Display only. UTF-16 offsets in the trimmed, bounded body, never a copy of a search query.
    var quotePreviewRange: NSRange?
    var quotedMaterials: [ChatMaterial]?
    var pickedMentions: [PickedGroupMention] = []

    var isEmpty: Bool { text.isEmpty && attachments.isEmpty && quotedText == nil && pickedMentions.isEmpty }

    func recoveryConversationID(for originalID: UUID) throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var input = Data("Fugue recovered draft/\(originalID.uuidString)/".utf8)
        input.append(try encoder.encode(self))
        return UUID(contentOf: input)
    }

    init(text: String = "", attachments: [MessageAttachment] = [], quotedText: String? = nil,
         quoteOrigin: QuoteOrigin? = nil, quotedMaterials: [ChatMaterial]? = nil, pickedMentions: [PickedGroupMention] = [],
         scope: DraftTurnScope? = nil, quotePreviewRange: NSRange? = nil) {
        self.scope = scope
        self.text = text
        self.attachments = attachments
        self.quotedText = quotedText
        self.quoteOrigin = quotedText == nil ? nil : quoteOrigin
        self.quotePreviewRange = self.quoteOrigin == nil ? nil : quotePreviewRange
        self.quotedMaterials = ChatMaterial.validated(quotedMaterials, text: quotedText)
        self.pickedMentions = pickedMentions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        attachments = try c.decodeIfPresent([MessageAttachment].self, forKey: .attachments) ?? []
        quotedText = try c.decodeIfPresent(String.self, forKey: .quotedText)
        quoteOrigin = quotedText == nil ? nil : try c.decodeIfPresent(QuoteOrigin.self, forKey: .quoteOrigin)
        quotePreviewRange = quoteOrigin == nil ? nil : (try? c.decode(NSRange.self, forKey: .quotePreviewRange))
        quotedMaterials = ChatMaterial.validated(try c.decodeIfPresent([ChatMaterial].self, forKey: .quotedMaterials), text: quotedText)
        scope = try c.decodeIfPresent(DraftTurnScope.self, forKey: .scope)
        pickedMentions = try c.decodeIfPresent([PickedGroupMention].self, forKey: .pickedMentions) ?? []
    }
}

/// A list row only needs the first line and attachment count, even for older drafts with embedded files.
enum ChatDraftPreview: Equatable, Decodable, Sendable {
    case empty, text(String), attachments(Int), quotation(String)

    private enum CodingKeys: String, CodingKey { case text, attachments, quotedText }

    init(text: String, attachmentCount: Int, quotedText: String?) {
        func firstLine(_ value: String) -> String? {
            let trimmed = value.drop(while: \.isWhitespace)
            let line = trimmed.prefix(while: { !$0.isNewline }).prefix(140)
            return line.isEmpty ? nil : String(line).trimmingCharacters(in: .whitespaces)
        }
        if let line = firstLine(text) { self = .text(line) }
        else if attachmentCount > 0 { self = .attachments(attachmentCount) }
        else if let quotedText, let line = firstLine(quotedText) { self = .quotation(line) }
        else { self = .empty }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let count: Int
        if values.contains(.attachments), try !values.decodeNil(forKey: .attachments) {
            count = try values.nestedUnkeyedContainer(forKey: .attachments).count ?? 0
        } else { count = 0 }
        self.init(text: try values.decodeIfPresent(String.self, forKey: .text) ?? "", attachmentCount: count,
                  quotedText: try values.decodeIfPresent(String.self, forKey: .quotedText))
    }

    var summary: String? {
        switch self {
        case .empty: nil
        case .text(let line): line
        case .attachments(1): String(localized: "1 个附件")
        case .attachments(let count): String(localized: "\(count) 个附件")
        case .quotation(let line): String(localized: "引用：\(line)")
        }
    }

    func matches(_ query: String, in conversation: Conversation) -> Bool {
        guard let summary else { return false }
        return summary.localizedStandardContains(query) || conversation.title.localizedStandardContains(query)
    }

    func heading(for conversation: Conversation) -> String? {
        guard conversation.messageCount == 0, Conversation.isDefaultTitle(conversation.title) else { return nil }
        guard case .text(let line) = self else { return summary }
        var heading = line
        line.enumerateSubstrings(in: line.startIndex..<line.endIndex, options: .bySentences) { sentence, _, _, stop in
            if let sentence { heading = sentence.trimmingCharacters(in: .whitespacesAndNewlines) }
            stop = true
        }
        return heading
    }
}

@Observable @MainActor
final class ChatDraftStore {
    static let shared: ChatDraftStore = {
        #if DEBUG && targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-ui-test-workspaces") || arguments.contains("-ui-test-model-picker") {
            if let directory = WorkspaceTestContent.persistentDirectory {
                return ChatDraftStore(directory: directory.appendingPathComponent("Drafts", isDirectory: true))
            }
            return ChatDraftStore(directory: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        }
        #endif
        return ChatDraftStore(directory: URL.applicationSupportDirectory.appendingPathComponent("Drafts"))
    }()
    private let directory: URL
    private nonisolated let ioQueue = DispatchQueue(label: "com.iosbox.chatDraftStore.io", qos: .userInitiated)
    private nonisolated let writeGenerations = OSAllocatedUnfairLock(initialState: [UUID: UInt64]())
    // Keep failed or in-flight async writes in memory so reads immediately see the latest state.
    @ObservationIgnored private var unsaved: [UUID: ChatDraft] = [:]
    private class WeakState { weak var value: ChatDraftState?; init(_ value: ChatDraftState) { self.value = value } }
    @ObservationIgnored private var states: [UUID: WeakState] = [:]
    private(set) var previews: [UUID: ChatDraftPreview] = [:]
    private(set) var draftDates: [UUID: Date] = [:]

    init(directory: URL) { self.directory = directory }

    private nonisolated func nextGeneration(for id: UUID) -> UInt64 {
        writeGenerations.withLock { map in
            let next = (map[id] ?? 0) &+ 1
            map[id] = next
            return next
        }
    }

    private nonisolated func isCurrentGeneration(_ generation: UInt64, for id: UUID) -> Bool {
        writeGenerations.withLock { $0[id] == generation }
    }

    @discardableResult
    private nonisolated static func writeDraftToDisk(_ draft: ChatDraft, directory: URL, url: URL) throws -> ChatDraft {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if draft.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return draft
        } else {
            var externalizedDraft = draft
            if !externalizedDraft.attachments.isEmpty {
                externalizedDraft.attachments = externalizedDraft.attachments.map {
                    (try? $0.externalized(into: CASBlobStore.shared)) ?? $0
                }
            }
            try JSONEncoder().encode(externalizedDraft).write(
                to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return externalizedDraft
        }
    }

    fileprivate func hasPendingWrite(for id: UUID) -> Bool { unsaved[id] != nil }

    /// Existing drafts have no timestamp in their JSON. Read the dates of actual draft files,
    /// so an unfinished reply in an old conversation can still be the first one in the inbox.
    func loadInboxPreviews() async {
        let directory = directory
        let known = previews
        let entries = await Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
            )) ?? []
            return files.compactMap { url -> (UUID, Date, ChatDraftPreview)? in
                guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      let preview = known[id] ?? Self.readPreview(at: url), preview != .empty else { return nil }
                return (id, date, preview)
            }
        }.value
        guard !Task.isCancelled else { return }
        for (id, date, preview) in entries where previews[id] != .empty && draftDates[id] == nil {
            previews[id] = preview
            draftDates[id] = date
        }
    }

    private nonisolated static func readPreview(at url: URL) -> ChatDraftPreview? {
        do {
            return try JSONDecoder().decode(ChatDraftPreview.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        } catch CocoaError.fileReadNoSuchFile {
            return .empty
        } catch { return nil }
    }

    func loadPreview(for id: UUID) async {
        guard previews[id] == nil else { return }
        let url = fileURL(id)
        let preview = await Task.detached(priority: .utility) { () -> ChatDraftPreview? in
            Self.readPreview(at: url)
        }.value
        // A save or deletion on the main actor takes precedence over an older disk read.
        if !Task.isCancelled, previews[id] == nil, let preview { previews[id] = preview }
    }

    func state(for id: UUID) -> ChatDraftState {
        if let state = states[id]?.value {
            if !state.isLoaded {
                state.load()
            }
            return state
        }
        states = states.filter { $0.value.value != nil }
        let state = ChatDraftState(id: id, store: self)
        states[id] = WeakState(state)
        state.load()
        return state
    }

    func load(_ id: UUID) throws -> ChatDraft {
        if let draft = unsaved[id] { return draft }
        let url = fileURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return ChatDraft() }
        return try JSONDecoder().decode(ChatDraft.self, from: Data(contentsOf: url))
    }

    func backupDraftPresence() -> @Sendable (UUID) -> Bool {
        let pending = Set(unsaved.keys)
        let folder = directory
        return { id in
            pending.contains(id) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(id.uuidString + ".json").path)
        }
    }

    func snapshots(for conversationIDs: [UUID]) throws -> [UUID: ChatDraft] {
        try Self.collectSnapshots(ids: conversationIDs, load: draftForRecovery)
    }

    func archiveSnapshots(for conversationIDs: [UUID]) async throws -> [UUID: ChatDraft] {
        // Capture loaded and pending editor state at the same point as enqueuing the disk read.
        // Later saves and removals run after the read on this same serial queue.
        let active = states.compactMapValues { $0.value?.currentDraft }
        let captured = unsaved.merging(active, uniquingKeysWith: { _, editor in editor })
        let folder = directory
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let saved = try Self.collectSnapshots(ids: conversationIDs) { id in
                        if let value = captured[id] { return value }
                        let path = folder.appendingPathComponent(id.uuidString + ".json")
                        guard FileManager.default.fileExists(atPath: path.path) else { return ChatDraft() }
                        return try JSONDecoder().decode(ChatDraft.self, from: Data(contentsOf: path))
                    }
                    continuation.resume(returning: saved)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private nonisolated static func collectSnapshots(ids: [UUID], load: (UUID) throws -> ChatDraft) throws -> [UUID: ChatDraft] {
        var result: [UUID: ChatDraft] = [:]
        var remaining = BackupService.maximumFileBytes / 4 * 3
        for id in ids {
            let draft = try load(id)
            guard !draft.isEmpty else { continue }
            remaining -= draft.text.utf8.count + (draft.quotedText?.utf8.count ?? 0)
            for attachment in draft.attachments {
                remaining -= (attachment.dataBase64?.utf8.count ?? 0) + (attachment.extractedText?.utf8.count ?? 0)
            }
            guard remaining >= 0 else { throw BackupError.fileTooLarge }
            result[id] = draft
        }
        return result
    }

    func draftForRecovery(_ id: UUID) throws -> ChatDraft {
        try states[id]?.value?.currentDraft ?? load(id)
    }

    /// A restore can be retried and never replaces a newer unsent local draft.
    func restoreIfEmpty(_ draft: ChatDraft, for id: UUID) throws -> Bool {
        let local = try draftForRecovery(id)
        guard !draft.isEmpty, local.isEmpty else { return false }
        try save(draft, for: id)
        states[id]?.value?.reloadRestoredDraft()
        return true
    }

    private func updateDraftDate(for id: UUID, isEmpty: Bool) {
        if isEmpty {
            if draftDates[id] != nil { draftDates[id] = nil }
            return
        }
        let now = Date()
        let existing = draftDates[id]
        let latestOther = draftDates.lazy.filter { $0.key != id }.map(\.value).max()
        let needsBump: Bool
        if let existing {
            needsBump = now.timeIntervalSince(existing) >= 60 || (latestOther.map { existing <= $0 } ?? false)
        } else {
            needsBump = true
        }
        if needsBump {
            draftDates[id] = now
        }
    }

    @discardableResult
    func save(_ draft: ChatDraft, for id: UUID) throws -> ChatDraft {
        let preview = ChatDraftPreview(text: draft.text, attachmentCount: draft.attachments.count, quotedText: draft.quotedText)
        if previews[id] != preview { previews[id] = preview }
        updateDraftDate(for: id, isEmpty: preview == .empty)
        _ = nextGeneration(for: id)
        let dir = directory
        let url = fileURL(id)
        do {
            let persisted = try ioQueue.sync {
                try Self.writeDraftToDisk(draft, directory: dir, url: url)
            }
            unsaved[id] = nil
            return persisted
        } catch {
            unsaved[id] = draft
            throw error
        }
    }

    /// Encodes and writes the draft on a serial background I/O queue so large image/PDF drafts
    /// never block `@MainActor` during typing autosave, while preserving strict linearizability
    /// against synchronous `save`, `remove`, and `load` calls.
    @discardableResult
    func saveAsync(_ draft: ChatDraft, for id: UUID) async throws -> ChatDraft? {
        let preview = ChatDraftPreview(text: draft.text, attachmentCount: draft.attachments.count, quotedText: draft.quotedText)
        if previews[id] != preview { previews[id] = preview }
        updateDraftDate(for: id, isEmpty: preview == .empty)
        unsaved[id] = draft
        let generation = nextGeneration(for: id)
        let dir = directory
        let url = fileURL(id)
        let generations = writeGenerations

        do {
            let committed: ChatDraft? = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ChatDraft?, Error>) in
                ioQueue.async {
                    let isCurrent = generations.withLock { $0[id] == generation }
                    guard isCurrent else {
                        continuation.resume(returning: nil)
                        return
                    }
                    do {
                        let persisted = try Self.writeDraftToDisk(draft, directory: dir, url: url)
                        continuation.resume(returning: persisted)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            guard let committed, isCurrentGeneration(generation, for: id) else { return nil }
            unsaved[id] = nil
            return committed
        } catch {
            // If a newer save/remove already superseded this write, do not report a stale error.
            guard isCurrentGeneration(generation, for: id) else { return nil }
            unsaved[id] = draft
            throw error
        }
    }

    /// Quarantines a damaged draft file alongside `Drafts/` without silent data loss, allowing
    /// the user to unblock sending in the conversation.
    func quarantineAndReset(_ id: UUID) throws {
        _ = nextGeneration(for: id)
        let dir = directory
        let url = fileURL(id)
        try ioQueue.sync {
            if FileManager.default.fileExists(atPath: url.path) {
                let stamp = Int(Date().timeIntervalSince1970)
                let archived = dir.appendingPathComponent("\(id.uuidString).corrupt-\(stamp).json")
                try FileManager.default.moveItem(at: url, to: archived)
            }
        }
        unsaved[id] = nil
        previews[id] = .empty
        draftDates[id] = nil
    }

    func remove(_ id: UUID, includingQuarantined: Bool = false) throws {
        // Late attachment completions must never recreate a deleted conversation's draft.
        states[id]?.value?.invalidate()
        states[id] = nil
        unsaved[id] = nil
        _ = nextGeneration(for: id)
        let url = fileURL(id)
        try ioQueue.sync {
            let directory = url.deletingLastPathComponent()
            if includingQuarantined, FileManager.default.fileExists(atPath: directory.path) {
                for archived in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where archived.lastPathComponent.hasPrefix(id.uuidString + ".corrupt-") && archived.pathExtension == "json" {
                    try FileManager.default.removeItem(at: archived)
                }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        previews[id] = .empty
        draftDates[id] = nil
    }

    private func fileURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
}

/// Shared by every presentation and in-flight attachment task for one conversation.
@Observable @MainActor
final class ChatDraftState {
    // Header and send controls only depend on the empty/nonempty transition.
    private(set) var hasText = false
    var requestOptions = ComposerRequestOptions() {
        didSet {
            if isLoaded, DraftTurnScope(oldValue) != DraftTurnScope(requestOptions) { scheduleAutosave() }
        }
    }
    var text = "" {
        didSet {
            let meaningful = text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
            if meaningful != hasText { hasText = meaningful }
            if !pickedMentions.isEmpty {
                pickedMentions = PickedGroupMention.updating(pickedMentions, from: oldValue, to: text)
            }
        }
    }
    private(set) var pickedMentions: [PickedGroupMention] = []
    var attachments: [MessageAttachment] = []
    var quotedText: String? {
        didSet { quoteOrigin = nil; quotedMaterials = nil; quotePreviewRange = nil }
    }
    var quoteOrigin: QuoteOrigin?
    var quotePreviewRange: NSRange?
    var quotedMaterials: [ChatMaterial]?
    func setQuote(_ text: String) {
        let excerpt = ChatQuote.excerpt(text)
        quotedText = excerpt
        if excerpt != text.trimmingCharacters(in: .whitespacesAndNewlines) {
            attachmentError = String(localized: "引用已截取前 1600 个字符。完整内容请查看原消息。")
        }
    }
    var processingAttachments = 0
    var attachmentError: String?
    var persistenceError: String?
    private(set) var savedText = ""
    private(set) var isLoaded = false
    private(set) var isDeleted = false
    private let id: UUID
    private let store: ChatDraftStore
    private var lastSavedDraft: ChatDraft?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private var unlockObserver: NotificationObserverToken?

    init(id: UUID, store: ChatDraftStore) {
        self.id = id
        self.store = store
        self.unlockObserver = NotificationObserverToken(
            name: UIApplication.protectedDataDidBecomeAvailableNotification,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.load()
            }
        }
    }

    var canSend: Bool {
        isLoaded && !isDeleted && processingAttachments == 0
            && (hasText || !attachments.isEmpty)
    }

    var hasContent: Bool {
        hasText || !attachments.isEmpty || quotedText?.isEmpty == false
    }

    // The navigation title should not observe keystrokes in the editor.
    var hasSavedContent: Bool { lastSavedDraft?.isEmpty == false }

    var isSaved: Bool {
        isLoaded && !isDeleted && persistenceError == nil && currentDraft == lastSavedDraft
    }

    func savedHeading(for conversation: Conversation) -> String? {
        guard let saved = lastSavedDraft else { return nil }
        return ChatDraftPreview(text: saved.text, attachmentCount: saved.attachments.count, quotedText: saved.quotedText)
            .heading(for: conversation)
    }

    fileprivate var currentDraft: ChatDraft? {
        guard isLoaded, !isDeleted else { return nil }
        return ChatDraft(text: text, attachments: attachments, quotedText: quotedText, quoteOrigin: quoteOrigin, quotedMaterials: quotedMaterials, pickedMentions: pickedMentions,
                         scope: hasContent ? DraftTurnScope(requestOptions) : nil, quotePreviewRange: quotePreviewRange)
    }

    func knowledgeFailureRecovery(in conversation: Conversation? = nil, sending options: GenerationOptions? = nil) -> @MainActor () -> Void {
        let submitted = currentDraft
        let preferences = requestOptions
        return { [self] in
            // A second window can be composing another question by the time retrieval fails.
            guard let submitted, !submitted.isEmpty, currentDraft?.isEmpty == true,
                  processingAttachments == 0, requestOptions == ComposerRequestOptions() else { return }
            var restored = preferences
            if let conversation, let reply = ConversationTree.activeMessages(in: conversation).last,
               reply.role == .assistant, reply.isStreaming, reply.content.isEmpty {
                restored.retryReplyID = reply.id
            }
            if let selected = options?.selectedMemoryIDs { restored.retryMemoryIDs = selected.sorted() }
            requestOptions = restored
            text = submitted.text
            attachments = submitted.attachments
            quotedText = submitted.quotedText
            quoteOrigin = submitted.quoteOrigin
            quotePreviewRange = submitted.quotePreviewRange
            quotedMaterials = submitted.quotedMaterials
            pickedMentions = submitted.pickedMentions
            save()
        }
    }

    fileprivate func reloadRestoredDraft() {
        autosaveTask?.cancel()
        isLoaded = false
        load()
    }

    func load() {
        guard !isLoaded, !isDeleted else { return }
        do {
            let draft = try store.load(id)
            lastSavedDraft = draft
            requestOptions = draft.scope?.options ?? ComposerRequestOptions()
            text = draft.text
            pickedMentions = draft.pickedMentions
            savedText = draft.text
            attachments = draft.attachments
            quotedText = draft.quotedText
            quoteOrigin = draft.quoteOrigin
            quotePreviewRange = draft.quotePreviewRange
            quotedMaterials = draft.quotedMaterials
            isLoaded = true
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    /// Archives an unreadable draft file when the user explicitly chooses to reset it.
    func discardUnreadableDraft() {
        guard !isDeleted else { return }
        do {
            try store.quarantineAndReset(id)
            lastSavedDraft = ChatDraft()
            requestOptions = ComposerRequestOptions()
            text = ""
            pickedMentions = []
            savedText = ""
            attachments = []
            quotedText = nil
            isLoaded = true
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    func save() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard isLoaded, !isDeleted else { return }
        guard let snapshot = currentDraft else { return }
        guard snapshot != lastSavedDraft || persistenceError != nil || store.hasPendingWrite(for: id) else { return }
        do {
            let persisted = try store.save(snapshot, for: id)
            if attachments == snapshot.attachments, attachments != persisted.attachments {
                attachments = persisted.attachments
            }
            lastSavedDraft = persisted
            savedText = persisted.text
            persistenceError = nil
        } catch { persistenceError = error.localizedDescription }
    }

    private static let backgroundSaves = BackgroundExecutionLease(taskName: "iOSBox.SaveDraft")

    /// Hold the editor through navigation and allow the serial writer to finish across scene suspension.
    func flushForTransition() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard let snapshot = currentDraft,
              snapshot != lastSavedDraft || persistenceError != nil || store.hasPendingWrite(for: id) else { return }
        let lease = Self.backgroundSaves.acquire {}
        Task {
            defer { Self.backgroundSaves.release(lease) }
            await saveAsync()
        }
    }

    func saveAsync() async {
        guard isLoaded, !isDeleted else { return }
        guard let snapshot = currentDraft else { return }
        guard snapshot != lastSavedDraft || persistenceError != nil || store.hasPendingWrite(for: id) else { return }
        do {
            guard let persisted = try await store.saveAsync(snapshot, for: id), !isDeleted else { return }
            // CAS conversion preserves order. Adopt the result only if the editor still
            // contains the exact attachments that were submitted for this write.
            if attachments == snapshot.attachments, attachments != persisted.attachments {
                attachments = persisted.attachments
            }
            lastSavedDraft = persisted
            savedText = persisted.text
            persistenceError = nil
        } catch {
            guard !isDeleted else { return }
            persistenceError = error.localizedDescription
        }
    }

    func addReadingCitation(_ citation: ReadingCitation, previewMatch: String? = nil) throws {
        guard isLoaded, !isDeleted else {
            throw CocoaError(.fileReadUnknown)
        }
        let quote = String(citation.quotedText.prefix(1200))
        let item = ChatMaterial(text: quote, origin: .book(citation))
        let heading = citation.quoteHeading + "\n"
        if materials.isEmpty, let previewMatch, !previewMatch.isEmpty, item.text.hasPrefix(heading) {
            let body = String(item.text.dropFirst(heading.count).drop(while: \.isWhitespace))
            if let match = body.range(of: previewMatch) {
                try replaceMaterials([item], previewRange: NSRange(match, in: body))
                return
            }
        }
        try appendMaterial(item)
    }

    func insertGroupMention(_ token: String, memberID: UUID? = nil) {
        var prefix = text
        if let atIndex = prefix.lastIndex(of: "@") {
            let tail = prefix[prefix.index(after: atIndex)...]
            if !tail.contains(where: \.isWhitespace) && !tail.contains("@") {
                prefix = String(prefix[..<atIndex])
            }
        }
        if let last = prefix.last, !last.isWhitespace {
            prefix.append(" ")
        }
        text = prefix + token + " "
        pickedMentions.append(.init(offset: prefix.utf16.count, token: token, memberID: memberID))
        save()
    }

    func scheduleAutosave(delayMilliseconds: Int = 450) {
        autosaveTask?.cancel()
        guard isLoaded, !isDeleted else { return }
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self, self.isLoaded, !self.isDeleted else { return }
            await self.saveAsync()
        }
    }

    func append(_ attachment: MessageAttachment) {
        guard isLoaded, !isDeleted else { return }
        do {
            try AttachmentProcessor.validate(attachments + [attachment])
            attachments.append(attachment)
            // The screen might already have disappeared while the file was being processed.
            save()
        } catch { attachmentError = error.localizedDescription }
    }

    fileprivate func invalidate() {
        autosaveTask?.cancel()
        autosaveTask = nil
        isDeleted = true
        lastSavedDraft = nil
        text = ""
        attachments = []
        quotedText = nil
    }
}

enum ChatQuote {
    static let limit = 1600

    static func excerpt(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
