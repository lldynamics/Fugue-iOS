import SwiftData
import UIKit
import XCTest
@testable import iOSBox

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
        let review = DraftAttachmentReview(sources: [saved], recognize: false)
        XCTAssertTrue(review.canIncludeOriginal)
        let textOnly = try XCTUnwrap(review.applying(.text, text: "Notes", coverage: nil, to: [saved]).first)
        XCTAssertTrue(textOnly.referencedCASDigests().isEmpty)
        XCTAssertNil(textOnly.hydratedData(from: .shared))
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

    func testWebDAVFilePathSelectionKeepsIndependentDestinations() {
        let personal = FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/personal.json")
        let work = FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/work.json")
        XCTAssertNotEqual(personal, work)
    }
}
