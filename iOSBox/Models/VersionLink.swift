import Foundation
import SwiftData

extension DocumentComparison.Change {
    var numericChange: Bool {
        EvidenceNumbers.tokens(before?.excerpt ?? "") != EvidenceNumbers.tokens(after?.excerpt ?? "")
    }
    var numberSummary: String {
        [before, after].map { EvidenceNumbers.tokens($0?.excerpt ?? "").joined(separator: " · ") }.joined(separator: " → ")
    }
}

struct VersionLink: Codable, Identifiable {
    var id: UUID { after }
    let before: UUID
    let after: UUID

    @MainActor static func connect(_ before: UUID, _ after: UUID, in context: ModelContext) throws {
        let previous = try context.fetch(FetchDescriptor<WorkspaceRecord>(predicate: #Predicate { $0.kind == "versions" }))
        let links = try previous.map { try JSONDecoder().decode(Self.self, from: $0.data) }
        var current = before
        var seen = Set([after])
        while let link = links.first(where: { $0.after == current }) {
            guard seen.insert(current).inserted else { throw ChatMaterial.Failure.changed }
            current = link.before
        }
        guard seen.insert(current).inserted else { throw ChatMaterial.Failure.changed }
        if links.contains(where: { $0.before == before && $0.after == after }) { return }
        guard !links.contains(where: { $0.after == after }) else { throw ChatMaterial.Failure.changed }
        try WorkspaceRecord.commit(in: context) {
            context.insert(WorkspaceRecord(kind: .versions, data: try JSONEncoder().encode(Self(before: before, after: after))))
        }
    }

    static func overlaps(_ source: ReadingCitation, _ changed: ReadingCitation) -> Bool {
        guard source.volumeID == changed.volumeID, source.chapterIndex == changed.chapterIndex,
              let a = source.utf16Offset, let b = changed.utf16Offset, a >= 0, b >= 0 else { return false }
        return a <= b ? b - a < source.excerpt.utf16.count : a - b < changed.excerpt.utf16.count
    }

    @MainActor static func impact(of sources: [ReadingCitation], in context: ModelContext) throws -> [String] {
        guard let volume = sources.first?.volumeID else { return [] }
        var affected: [String] = []
        let notes = try context.fetch(FetchDescriptor<ReadingAnnotation>(predicate: #Predicate { $0.volumeID == volume }))
        for note in notes where sources.contains(where: { overlaps(note.snapshot.citation, $0) }) {
            affected.append(note.bookTitle + " · " + note.chapterTitle + " · " + note.excerpt.prefix(80))
        }
        try context.enumerate(FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.assistanceMetadataData != nil }), batchSize: 100) { msg in
            guard let chat = msg.conversation, !chat.isDeleted, !msg.isContextDivider else { return }
            let meta = msg.assistanceMetadata
            guard !meta.isExcludedFromContext, !msg.isStreaming, msg.role == .assistant || msg.role == .user else { return }
            var links = ReadingReferences(knowledge: meta.knowledgeEvidence, book: meta.bookReply,
                                          friend: chat.activeBookFriend, limits: chat.readingChapterLimits).sources
            if case .book(let citation) = meta.quoteOrigin { links.append(citation) }
            for item in meta.quotedMaterials ?? [] {
                if case .book(let citation) = item.origin { links.append(citation) }
            }
            if links.contains(where: { reference in sources.contains(where: { overlaps(reference, $0) }) }) {
                var line = (msg.isBookmarked ? "★ " : "") + chat.title + " · " + String(msg.content.prefix(80))
                if chat.assistanceSettings.stageSummaries?.contains(where: { $0.sourceIDs.contains(msg.id) && !$0.notes.text.isEmpty }) == true {
                    line += " · " + String(localized: "阶段总结")
                }
                affected.append(line)
            }
        }
        return affected.isEmpty ? [] : ["## " + String(localized: "引用位置重叠，建议人工复核")] + affected
    }
}
