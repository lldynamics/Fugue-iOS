import SwiftData
import UIKit
import XCTest
@testable import iOSBox
import FugueCore

@MainActor
final class FugueFunctionalAuditTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testSavedDraftKeepsPDFOriginalReviewOption() throws {
        let folder = try directory()
        let draftID = UUID()
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 240, height: 160)).pdfData { renderer in
            renderer.beginPage()
            NSString(string: "Field notes").draw(at: CGPoint(x: 16, y: 16), withAttributes: nil)
        }
        let attachment = MessageAttachment(kind: .document, fileName: "field-notes.pdf", mimeType: "application/pdf",
                                           dataBase64: pdf.base64EncodedString(), byteSize: pdf.count)
        try ChatDraftStore(directory: folder).save(ChatDraft(attachments: [attachment]), for: draftID)
        let reopened = try ChatDraftStore(directory: folder).load(draftID)
        let saved = try XCTUnwrap(reopened.attachments.first)
        XCTAssertEqual(saved.hydratedData(from: .shared), pdf)
        XCTAssertEqual(saved.draftDeliveryLabel, String(localized: "自动匹配模型"))
        XCTAssertEqual(saved.deliveryLabel(compact: true), String(localized: "自动"))
        let review = DraftAttachmentReview(sources: [saved], recognize: false)
        XCTAssertTrue(review.canIncludeOriginal)
        let textOnly = try XCTUnwrap(review.applying(.text, text: "Notes", coverage: nil, to: [saved]).first)
        XCTAssertEqual(textOnly.draftDeliveryLabel, String(localized: "仅文字"))
        XCTAssertTrue(textOnly.referencedCASDigests().isEmpty)
        XCTAssertNil(textOnly.hydratedData(from: .shared))
    }

    func testLongSharedPDFTextCanBeAppliedWithoutManualTrimming() throws {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 420)
        let line = String(repeating: "Field notes ", count: 6) as NSString
        let pdf = UIGraphicsPDFRenderer(bounds: rect).pdfData { renderer in
            for _ in 0..<90 {
                renderer.beginPage()
                for index in 0..<45 {
                    line.draw(at: CGPoint(x: 8, y: 8 + Double(index) * 9), withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 7, weight: .regular)])
                }
            }
        }
        let attachment = MessageAttachment(kind: .document, fileName: "field-notes.pdf", mimeType: "application/pdf",
                                           dataBase64: pdf.base64EncodedString(), byteSize: pdf.count, sendOriginalPDF: true)
        let result = AttachmentProcessor.extractPDFText(from: pdf)
        XCTAssertEqual(result.coverage?.isTruncated, true)
        XCTAssertGreaterThan(result.text.count, AttachmentProcessor.maxTextCharacters - 300)
        XCTAssertLessThanOrEqual(result.text.count, AttachmentProcessor.maxTextCharacters)
        let review = DraftAttachmentReview(sources: [attachment], recognize: false)
        let selected = try review.applying(.both, text: result.text, coverage: result.coverage, to: [attachment])
        XCTAssertEqual(selected.count, 2)
        XCTAssertEqual(selected.map(\.draftDeliveryLabel), [String(localized: "仅原件"), String(localized: "仅文字")])
        XCTAssertEqual(selected.map { $0.deliveryLabel(compact: true) }, [String(localized: "原件"), String(localized: "文字")])
        XCTAssertEqual(selected.first?.dataBase64, attachment.dataBase64)
        XCTAssertEqual(selected.last?.extractedText, result.text)
    }

    func testRenamedChatAvailableInExistingPersistentIndex() async throws {
        let folder = try directory()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("audit.store"))
        let container = try ModelContainer(for: schema, configurations: configuration)
        let chat = Conversation(title: "Mountainquartz")
        container.mainContext.insert(chat)
        try container.mainContext.save()
        let search = ConversationHistorySearch()
        _ = try await search.rebuildIndex(in: container)
        let first = try await search.results(for: HistorySearchQuery(text: "Mountainquartz"), in: container)
        XCTAssertEqual(first.map(\.id), [chat.id])
        chat.rename(to: "Riverfeldspar")
        try container.mainContext.save()
        let renamed = try await search.results(for: HistorySearchQuery(text: "Riverfeldspar"), in: container)
        XCTAssertEqual(renamed.map(\.id), [chat.id])
    }
}
