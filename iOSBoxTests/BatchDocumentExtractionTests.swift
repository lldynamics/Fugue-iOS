import Foundation
import SwiftData
import Testing
@testable import iOSBox
import FugueCore

@Suite("Chunked Map-Reduce Document Extraction", .serialized)
@MainActor
struct BatchDocumentExtractionTests {
    @Test("Oversized chapters split with overlap and preserve exact original UTF-16 offsets")
    func oversizedChapterSplitPreservesOffsets() {
        let prefix = String(repeating: "背景说明段落内容。\n\n", count: 80)
        let needle = "关键条款：总金额 500 万元。"
        let suffix = String(repeating: "补充说明细节内容。\n\n", count: 80)
        let fullText = prefix + needle + "\n\n" + suffix
        let expectedOffset = (fullText as NSString).range(of: needle).location

        let passage = KnowledgePassage(
            id: 1,
            volumeID: UUID(),
            documentTitle: "大合同",
            sectionTitle: "第一章",
            excerpt: fullText,
            chapterIndex: 0,
            utf16Offset: 0
        )

        let slices = DocumentBatchExtractor.splitOversizedPassage(passage, maxBytes: 1_500, overlapUTF16: 120)
        #expect(slices.count >= 3)

        let matchingSlice = slices.first { $0.excerpt.contains(needle) }
        #expect(matchingSlice != nil)
        if let matchingSlice, let localRange = matchingSlice.excerpt.range(of: needle) {
            let computed = (matchingSlice.utf16Offset ?? 0) + NSRange(localRange, in: matchingSlice.excerpt).location
            #expect(computed == expectedOffset)
        }
    }

    @Test("Row limits preserve later citations and field boundaries remain distinct")
    func rowIdentityAndCitationsAtCapacity() {
        typealias Cell = ModelWorkshop.ExtractCell
        let source = ReadingCitation(KnowledgePassage(id: 1, volumeID: UUID(), documentTitle: "Book",
            sectionTitle: "Ch", excerpt: "evidence", chapterIndex: 0, utf16Offset: 0))
        let first = [Cell(value: "a\u{1F}b", column: "A", row: 1, source: nil),
                     Cell(value: "c", column: "B", row: 1, source: nil)]
        let second = [Cell(value: "a", column: "A", row: 2, source: nil),
                      Cell(value: "b\u{1F}c", column: "B", row: 2, source: nil)]
        let later = [Cell(value: "full", column: "A", row: 1, source: nil),
                     Cell(value: first[0].value, column: "A", row: 2, source: source),
                     Cell(value: "c", column: "B", row: 2, source: nil)]
        let result = DocumentBatchExtractor.mergeAndDeduplicateRows([first + second, later], columns: ["A", "B"], maxRows: 2)
        #expect(result.map(\.value) == (first + second).map(\.value))
        #expect(result.first?.source == source)
        #expect(DocumentBatchExtractor.estimatedBatchCount(forTotalBytes: .max, batchByteBudget: .max) == 1)
    }

    @Test("Multi-batch extraction handles >120 KB documents, reports progress, deduplicates rows, and verifies citations")
    func multiBatchExtractionOver120KB() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let spec = ModelSpec(id: "extractor-1")
        let provider = ProviderConfig(name: "Mock", protocolType: .openAICompatible, baseURL: "http://127.0.0.1/v1", models: [spec])
        container.mainContext.insert(provider)

        let accepted = AppCompliance.hasAcceptedAIDisclosure()
        AppCompliance.setAcceptedAIDisclosure(true)
        defer { AppCompliance.setAcceptedAIDisclosure(accepted) }

        let volID = UUID()
        let filler = String(repeating: "财务报表附注说明文本内容，用于扩充章节体积以超过单批限制。\n", count: 1_000) // ~90 KB
        let c1Text = filler + "\nITEM_ALPHA price=100\n"
        let c2Text = filler + "\nITEM_ALPHA price=100\nITEM_BETA price=250\n"
        let sources = [
            KnowledgePassage(id: 1, volumeID: volID, documentTitle: "年度报告", sectionTitle: "附注一", excerpt: c1Text, chapterIndex: 0, utf16Offset: 0),
            KnowledgePassage(id: 2, volumeID: volID, documentTitle: "年度报告", sectionTitle: "附注二", excerpt: c2Text, chapterIndex: 1, utf16Offset: 0)
        ]
        #expect(c1Text.utf8.count + c2Text.utf8.count > 120_000)

        var callCount = 0
        let model = TaskModel(provider: provider, spec: spec) { request in
            callCount += 1
            let inputText = request.messages.first?.content ?? ""
            let responseJSON: String
            if inputText.contains("ITEM_BETA") {
                responseJSON = """
                [
                  [{"column":"项目","value":"Alpha","source":1,"quote":"ITEM_ALPHA"},{"column":"金额","value":"100","source":1,"quote":"price=100"}],
                  [{"column":"项目","value":"Beta","source":1,"quote":"ITEM_BETA"},{"column":"金额","value":"250","source":1,"quote":"price=250"}]
                ]
                """
            } else if inputText.contains("ITEM_ALPHA") {
                responseJSON = """
                [
                  [{"column":"项目","value":"Alpha","source":1,"quote":"ITEM_ALPHA"},{"column":"金额","value":"100","source":1,"quote":"price=100"}]
                ]
                """
            } else {
                responseJSON = "[]"
            }
            return AsyncThrowingStream { continuation in
                continuation.yield(.contentDelta(responseJSON))
                continuation.finish()
            }
        }

        var progressUpdates: [(Int, Int)] = []
        let cells = try await ModelWorkshop.extractRows(
            sources: sources,
            columns: ["项目", "金额"],
            model: model,
            batchByteBudget: 96_000
        ) { completed, total in
            progressUpdates.append((completed, total))
        }

        #expect(callCount >= 2)
        #expect(progressUpdates.count == callCount)
        #expect(progressUpdates.last?.0 == progressUpdates.last?.1)

        // Duplicate Alpha row across batches must deduplicate cleanly into 2 distinct rows (4 cells).
        let rowCount = Set(cells.map(\.row)).count
        #expect(rowCount == 2)
        let values = cells.filter { $0.column == "项目" }.map(\.value)
        #expect(values == ["Alpha", "Beta"])

        // Citations must preserve real UTF-16 offset in original chapters.
        let betaCell = try #require(cells.first { $0.value == "Beta" })
        #expect(betaCell.source?.chapterIndex == 1)
        #expect(betaCell.source?.utf16Offset == (c2Text as NSString).range(of: "ITEM_BETA").location)
    }
}
