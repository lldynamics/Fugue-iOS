import Foundation
import SwiftData
import FugueCore
import FuguePersistence

/// Chapter excerpts are exact substrings with original UTF-16 positions, including
/// for a selection containing composed characters or spanning a line break.
struct DeepReadingFocus: Identifiable, Sendable {
    let id = UUID()
    let volumeID: UUID
    let title: String
    let chapter: Int
    let section: String
    let selected: ReadingCitation?

    init?(selection: ReadingCitation) {
        guard let position = ReadingCitation.validLocation(index: selection.chapterIndex, offset: selection.utf16Offset) else { return nil }
        volumeID = selection.volumeID
        title = selection.documentTitle
        chapter = position.index
        section = selection.chapter
        selected = selection
    }

    init(volumeID: UUID, title: String, chapter: Int, section: String) {
        self.volumeID = volumeID
        self.title = title
        self.chapter = chapter
        self.section = section
        selected = nil
    }

    @MainActor
    func digest(in context: ModelContext, through limit: Int?) throws -> String {
        guard limit.map({ chapter <= $0 }) ?? true,
              let book = try BookLibrary.find(volumeID, in: context), book.title == title,
              book.chapterManifest.indices.contains(chapter),
              book.chapterManifest[chapter].title == section else { throw ChatMaterial.Failure.changed }
        return book.chapterManifest[chapter].blobDigest
    }

    struct Excerpts: Sendable {
        let main: [ReadingCitation]
        let nearby: [ReadingCitation]
        let sampled: Bool
    }

    @concurrent func load(digest: String) async throws -> Excerpts {
        try Task.checkCancellation()
        guard let text = CASBlobStore.shared.loadText(forDigest: digest) else { throw BookImportError.unavailable }
        return try excerpts(in: text)
    }

    func excerpts(in text: String) throws -> Excerpts {
        func citation(_ slice: Substring, number: Int) -> ReadingCitation? {
            let start = slice.drop(while: \.isWhitespace)
            guard !start.isEmpty else { return nil }
            let pos = text[..<start.startIndex].utf16.count
            return ReadingCitation(KnowledgePassage(id: number, volumeID: volumeID, documentTitle: title, sectionTitle: section,
                excerpt: String(start).trimmingCharacters(in: .whitespacesAndNewlines), chapterIndex: chapter, utf16Offset: pos))
        }
        if let selected {
            guard let offset = selected.utf16Offset, offset >= 0,
                  let range = Range(NSRange(location: offset, length: selected.excerpt.utf16.count), in: text),
                  text[range] == selected.excerpt, selected.excerpt.contains(where: { !$0.isWhitespace }) else {
                throw ChatMaterial.Failure.changed
            }
            let before = citation(text[..<range.lowerBound].suffix(320), number: 2)
            let after = citation(text[range.upperBound...].prefix(320), number: 3)
            return Excerpts(main: [selected], nearby: [before, after].compactMap { $0 }, sampled: false)
        }
        let length = text.count
        try Task.checkCancellation()
        let sampled = length > 1200
        let parts: [Substring]
        if sampled {
            let middle = text.index(text.startIndex, offsetBy: length / 2 - 200)
            parts = [text.prefix(400), text[middle...].prefix(400), text.suffix(400)]
        } else {
            parts = [text[...]]
        }
        let sources = parts.enumerated().compactMap { citation($0.element, number: $0.offset + 1) }
        guard !sources.isEmpty else { throw BookImportError.noText }
        return Excerpts(main: sources, nearby: [], sampled: sampled)
    }
}

enum DeepReadingTask: String, CaseIterable {
    case guide, explain, connect, practice, question

    var title: String {
        switch self {
        case .guide: String(localized: "阅读导引")
        case .explain: String(localized: "解释概念")
        case .connect: String(localized: "联系前后文")
        case .practice: String(localized: "阅读自测")
        case .question: String(localized: "自由提问")
        }
    }

    var prompt: String {
        switch self {
        case .guide: String(localized: "请根据所选原文梳理主旨、关键线索和两个值得带着读的问题。指出仅凭摘录无法确定的地方。")
        case .explain: String(localized: "请找出选段的核心概念，用通俗语言解释它在这里的含义，并用原句说明。")
        case .connect: String(localized: "请对照选段和相关上下文，说明它承接了什么，又引出了什么。标出对应的原句。")
        case .practice: String(localized: "请根据原文出一道需要理解才能回答的问题。先等我回答，再用原句解释。")
        case .question: ""
        }
    }
}

struct ReadingDraftRequest: Sendable {
    let text: String
    var sources: [ReadingCitation] = []
    var focused = false

    var materials: [ChatMaterial] {
        sources.map { source in
            // Use the same compact heading recognized by the composer when
            // the full label would push the selected text beyond the quote limit.
            let quoted = source.quotedText
            if quoted.count <= ChatQuote.limit { return ChatMaterial(text: quoted, origin: .book(source)) }
            let heading = SavedLibraryItem.quoteHeading(source.documentTitle + " · " + source.chapter)
            return ChatMaterial(text: "《\(heading)》 " + source.excerpt, origin: .book(source))
        }
    }

    @MainActor
    func append(to draft: ChatDraftState) throws {
        guard draft.isLoaded, !draft.isDeleted else { throw ChatMaterial.Failure.changed }
        var items = draft.materials
        for item in materials where !items.contains(item) { items.append(item) }
        guard items.count <= ChatMaterial.maximum else { throw ChatMaterial.Failure.limit }
        let previous = draft.text
        draft.text = previous.isEmpty ? text : previous + "\n\n" + text
        do {
            try draft.replaceMaterials(items)
        } catch {
            draft.text = previous
            draft.save()
            throw error
        }
    }

    @MainActor
    func create(in context: ModelContext, store: ChatDraftStore = .shared) throws -> Conversation {
        guard PersistenceController.canCommitUserData(in: context) else { throw BookImportError.cannotSave }
        let items = materials
        guard let quote = ChatMaterial.composed(items) else { throw ChatMaterial.Failure.limit }
        let chat = Conversation()
        chat.assistanceSettings.usePersonalMemory = false
        chat.assistanceSettings.scopedMemoryIDs = []
        do {
            try store.save(.init(text: text, quotedText: quote, quoteOrigin: items.count == 1 ? items[0].origin : nil,
                                 quotedMaterials: items), for: chat.id)
            try context.transaction { context.insert(chat); try context.save() }
        } catch {
            try? store.remove(chat.id)
            throw error
        }
        CloudSyncRuntime.shared.markWorkspaceChanged(in: context)
        return chat
    }
}
