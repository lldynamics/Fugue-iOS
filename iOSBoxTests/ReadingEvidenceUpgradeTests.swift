import XCTest
import SwiftData
@testable import iOSBox
import FugueCore
import FuguePersistence

@MainActor
final class ReadingEvidenceUpgradeTests: XCTestCase {
    private func passage(_ excerpt: String, offset: Int = 0, chapter: Int = 0, volume: UUID = UUID()) -> KnowledgePassage {
        KnowledgePassage(id: 1, volumeID: volume, documentTitle: "Field guide", sectionTitle: "River",
                         excerpt: excerpt, chapterIndex: chapter, utf16Offset: offset)
    }

    func testOnlyRenderedUnambiguousCitationsCountAndRepeatedLinksAreCountedOnce() throws {
        let a = passage("Blue boat"), b = passage("Red boat", offset: 10)
        let refs = ReadingReferences(knowledge: .init(query: "river", passages: [a, b]))
        let first = ReadingCitation(a).marker, second = ReadingCitation(b).marker
        let prose = "# Header \(first)\n\n- \(first)\n\n> \(first)\n\n\u{0060}\(second)\u{0060}"
        let report = ReadingEvidenceReport(refs, reply: prose)
        XCTAssertEqual(report.citedNumbers, [1])
        XCTAssertEqual(report.references.sources.count, 2)
        XCTAssertNotEqual(report.label(for: refs.sources[0]), report.label(for: refs.sources[1]))
        for text in [second.replacingOccurrences(of: "River", with: "Unknown"),
                     "[Document · River]", "[\(second)](https://example.org)", "[x](iosbox-reading://passage/1)",
                     "~~~plain\n\(second)\n~~~", "$$\(second)$$", ""] {
            XCTAssertTrue(ReadingEvidenceReport(refs, reply: text).citedNumbers.isEmpty, text)
        }
        let table = "| one | two |\n| --- | --- |\n| \(first) | \(second) |"
        XCTAssertEqual(ReadingEvidenceReport(refs, reply: table).citedNumbers, [1, 2])
    }

    func testReportUsesLatestCheckForCurrentVersionAndRejectsInvalidOrRestrictedEvidence() throws {
        let source = ReadingCitation(passage("A blue boat", chapter: 2))
        let match = ClaimCheckRecord.Statement(text: "Blue", verdict: "原文支持", quote: "blue", citation: source)
        let conflict = ClaimCheckRecord.Statement(text: "Red", verdict: "原文相悖", quote: "blue", citation: source)
        let forged = ClaimCheckRecord.Statement(text: "Unknown", verdict: "原文支持", quote: "forged quote", citation: source)
        let old = ClaimCheckRecord(date: .distantPast, checkedText: "Blue", model: "old", statements: [match])
        let fresh = ClaimCheckRecord(checkedText: "Boats", model: "new", statements: [match, conflict, forged])
        let report = try XCTUnwrap(ReadingClaimReport.latest([fresh, old], allowedBook: source.volumeID,
                                                            chapterLimits: [source.volumeID: 2]))
        XCTAssertEqual(report.supported, 1)
        XCTAssertEqual(report.contradicted, 1)
        XCTAssertEqual(report.insufficient, 1)
        XCTAssertTrue(report.needsReview)
        XCTAssertTrue(report.correctionDraft.contains("Red"))
        XCTAssertTrue(report.correctionDraft.contains("blue"))
        XCTAssertFalse(report.correctionDraft.contains("forged quote"))
        XCTAssertFalse(report.correctionDraft.contains(source.volumeID.uuidString))
        XCTAssertNil(ReadingClaimReport(fresh, allowedBook: UUID(), chapterLimits: [:]))
        XCTAssertNil(ReadingClaimReport(fresh, allowedBook: nil, chapterLimits: [source.volumeID: 1]))
        XCTAssertNil(ReadingClaimReport.latest(nil, allowedBook: nil, chapterLimits: [:]))

        let englishSupport = ClaimCheckSheet.Finding(claim: "Boat is blue", verdict: "supported", source: 1, quote: "blue").statement(in: [source])
        let englishConflict = ClaimCheckSheet.Finding(claim: "Boat is red", verdict: "contradicted", source: 1, quote: "blue").statement(in: [source])
        let supportedOnly = ClaimCheckRecord(checkedText: "Blue", model: "en", statements: [englishSupport])
        let supportedReport = try XCTUnwrap(ReadingClaimReport(supportedOnly, allowedBook: source.volumeID, chapterLimits: [source.volumeID: 2]))
        XCTAssertEqual(supportedReport.supported, 1)
        XCTAssertFalse(supportedReport.needsReview)
        let mixedEnglish = ClaimCheckRecord(checkedText: "Mixed", model: "en", statements: [englishSupport, englishConflict])
        let mixedReport = try XCTUnwrap(ReadingClaimReport(mixedEnglish, allowedBook: source.volumeID, chapterLimits: [source.volumeID: 2]))
        XCTAssertEqual(mixedReport.supported, 1)
        XCTAssertEqual(mixedReport.contradicted, 1)
        XCTAssertTrue(mixedReport.needsReview)
    }

    func testReferenceExportSeparatesRetrievedAndCitedAndOmitsCheckContentByDefault() throws {
        let container = try database()
        let context = container.mainContext
        let a = passage("text one"), b = passage("text two", offset: 23)
        let chat = Conversation(title: "Local")
        let reply = ChatMessage(role: .assistant, content: "Answer \(ReadingCitation(b).marker)")
        context.insert(chat)
        context.insert(reply)
        reply.conversation = chat
        let references = KnowledgeEvidence(query: "a", passages: [a, b])
        let record = ClaimCheckRecord(checkedText: "private claim", model: "private model", statements: [
            .init(text: "private claim", verdict: "材料不足", quote: nil, citation: nil)
        ])
        reply.assistanceMetadata.knowledgeEvidence = references
        reply.assistanceMetadata.claimChecks = [record]
        try context.save()
        let report = ReadingEvidenceReport(ReadingReferences(knowledge: references), reply: reply.content)
        let checks = try XCTUnwrap(ReadingClaimReport(record, allowedBook: nil, chapterLimits: [:]))
        let included = ConversationExporter.makeMarkdown(for: chat, options: .init(includesReferences: true))
        XCTAssertTrue(included.contains(report.summary))
        XCTAssertTrue(included.contains(checks.summary))
        XCTAssertTrue(included.contains("text one") && included.contains("text two"))
        XCTAssertFalse(included.contains("private claim"))
        let hidden = ConversationExporter.makeMarkdown(for: chat, options: .init())
        XCTAssertFalse(hidden.contains(report.summary) || hidden.contains(checks.summary) || hidden.contains("text one"))
    }

    func testChapterSamplingAndSelectionContextRoundTripExactUnicodeLocations() throws {
        let chapter = "始" + String(repeating: "工地👨🏽‍🚀 café\n", count: 200) + "结尾"
        let focus = DeepReadingFocus(volumeID: UUID(), title: "Book", chapter: 0, section: "River")
        let sampled = try focus.excerpts(in: chapter)
        XCTAssertTrue(sampled.sampled)
        XCTAssertEqual(sampled.main.count, 3)
        let middle = sampled.main[1]
        let selected = try XCTUnwrap(middle.selecting((middle.excerpt as NSString).range(of: "👨🏽‍🚀")))
        let slice = try XCTUnwrap(DeepReadingFocus(selection: selected))
        let context = try slice.excerpts(in: chapter)
        XCTAssertEqual(context.main, [selected])
        XCTAssertEqual(context.nearby.count, 2)
        XCTAssertThrowsError(try slice.excerpts(in: "text changed"))
        for item in sampled.main + context.main + context.nearby {
            XCTAssertLessThanOrEqual(item.excerpt.count, 400)
            let page = try BookReadingPage.make(chapters: [BookChapter(title: "River", text: chapter)],
                                                preferred: 0, citation: item)
            XCTAssertTrue(page.located)
        }
        let small = try focus.excerpts(in: "  Small chapter.  ")
        XCTAssertFalse(small.sampled)
        XCTAssertEqual(small.main.first?.utf16Offset, 2)
        XCTAssertThrowsError(try focus.excerpts(in: " \n"))
        let label = String(repeating: "长", count: 300)
        let longTitle = DeepReadingFocus(volumeID: UUID(), title: label, chapter: 0, section: label)
        let body = String(repeating: "原文", count: 600)
        let full = try longTitle.excerpts(in: body)
        let item = try XCTUnwrap(ReadingDraftRequest(text: "Guide", sources: full.main).materials.first)
        XCTAssertEqual(ComposerQuoteSummary(quoted: item.text, origin: item.origin).excerpt, body)
    }

    func testReadingDraftPreservesExistingTextAndOriginsAndRefusesOverflow() throws {
        let container = try database()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ChatDraftStore(directory: folder)
        let first = ReadingCitation(passage("old"))
        let second = ReadingCitation(passage("new"))
        let comparison = ReadingDraftRequest(text: "Compare", sources: [first, second])
        let chat = try comparison.create(in: container.mainContext, store: store)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.assistanceSettings.usePersonalMemory)
        XCTAssertTrue(chat.assistanceSettings.knowledgeVolumeIDs.isEmpty)
        let draft = store.state(for: chat.id)
        let correction = ReadingDraftRequest(text: "Revise", sources: [first])
        try correction.append(to: draft)
        try ReadingDraftRequest(text: "Check").append(to: draft)
        let saved = try store.load(chat.id)
        XCTAssertEqual(saved.text, "Compare\n\nRevise\n\nCheck")
        XCTAssertEqual(saved.quotedMaterials, comparison.materials)
        XCTAssertFalse(saved.quotedText?.contains(first.volumeID.uuidString) ?? true)
        let overflow = ReadingDraftRequest(text: "Overflow", sources: (0..<ChatMaterial.maximum).map {
            ReadingCitation(passage("text \($0)"))
        })
        XCTAssertThrowsError(try overflow.append(to: draft))
        XCTAssertEqual(try store.load(chat.id), saved)
        XCTAssertEqual(draft.text, saved.text)
    }

    func testDiffDistinguishesChangedAddedRemovedLinesAndPreservesOrder() throws {
        func rows(_ strings: [String]) -> [ReadingCitation] { strings.map { ReadingCitation(passage($0)) } }
        let old = rows(["A", "old", "B", "C", "D", "removed", "E"])
        let new = rows(["A", "new", "B", "C", "added", "D", "E"])
        let result = try DocumentComparison.compare(before: old, after: new)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.modified, 1)
        XCTAssertEqual(result.changes.map(\.kind), [.changed, .added, .removed])
        XCTAssertEqual(result.changes.first?.sources.map(\.excerpt), ["old", "new"])
        XCTAssertEqual(result.changes.last?.before?.excerpt, "removed")
        XCTAssertTrue(try DocumentComparison.compare(before: old, after: old).changes.isEmpty)
        let large = Array(repeating: old[0], count: DocumentComparison.maximumLines + 1)
        XCTAssertThrowsError(try DocumentComparison.compare(before: old, after: large))
    }

    func testDiffReadsOnlySelectedChapterAndHighlightsAroundFirstChangeInALongLine() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CASBlobStore(rootDirectory: folder)
        let common = String(repeating: "树🌳", count: 450)
        func document(_ suffix: String, selected: Int?) throws -> DocumentComparison.Document {
            var manifest = try BookChapterCASHelper.shardChapters([
                BookChapter(title: "Broken", text: "Unavailable chapter"),
                BookChapter(title: "Tree", text: "首行\r\n\n  \n" + common + suffix)
            ], into: store)
            manifest[0].blobDigest = String(repeating: "0", count: 64)
            return .init(id: UUID(), title: "Tree", chapters: manifest, selected: selected)
        }
        let old = try document("old", selected: 1), new = try document("new", selected: 1)
        XCTAssertThrowsError(try document("old", selected: nil).lines(store: store))
        let diff = try DocumentComparison.compare(before: old.lines(store: store), after: new.lines(store: store))
        let change = try XCTUnwrap(diff.changes.first)
        XCTAssertEqual(diff.modified, 1)
        XCTAssertTrue(change.shortened)
        XCTAssertTrue(change.after?.excerpt.hasSuffix("new") == true)
        XCTAssertEqual(change.before?.excerpt.count, 480)
        XCTAssertTrue(try BookReadingPage.make(manifest: old.chapters, preferred: 1, citation: change.before, store: store).located)
        XCTAssertTrue(try BookReadingPage.make(manifest: new.chapters, preferred: 1, citation: change.after, store: store).located)
    }

    func testGuideHonorsChapterLimitAndDetectsChangedManifests() throws {
        let db = try database()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CASBlobStore(rootDirectory: folder)
        let manifest = try BookChapterCASHelper.shardChapters([
            BookChapter(title: "First", text: "Earlier"), BookChapter(title: "Last", text: "Later")
        ], into: store)
        let book = BookVolume(id: UUID(), title: "Test", chapterManifest: manifest)
        db.mainContext.insert(book)
        try db.mainContext.save()
        let focus = DeepReadingFocus(volumeID: book.id, title: book.title, chapter: 1, section: "Last")
        XCTAssertThrowsError(try focus.digest(in: db.mainContext, through: 0))
        XCTAssertEqual(try focus.digest(in: db.mainContext, through: 1), manifest[1].blobDigest)
        book.chapterManifest = Array(manifest.prefix(1))
        XCTAssertThrowsError(try focus.digest(in: db.mainContext, through: nil))
    }

    private func database() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
}
