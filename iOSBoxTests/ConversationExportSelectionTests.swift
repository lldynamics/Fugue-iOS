import PDFKit
import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class ConversationExportSelectionTests: XCTestCase {
    func testScopedExportDoesNotExposeConversationTitle() throws {
        let chat = Conversation(title: "Private unselected prompt")
        let message = ChatMessage(role: .assistant, content: "Selected answer")
        message.conversation = chat
        chat.messages = [message]
        let options = ConversationExporter.Options(messageIDs: [message.id])
        let markdown = ConversationExporter.makeMarkdown(for: chat, options: options)
        XCTAssertTrue(markdown.contains("Selected answer"))
        XCTAssertFalse(markdown.contains("Private unselected prompt"))
        let url = try ConversationExporter.writeMarkdownFile(for: chat, options: options)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertFalse(url.lastPathComponent.contains("Private unselected prompt"))
        XCTAssertTrue(ConversationExporter.makeMarkdown(for: chat).contains("Private unselected prompt"))
        XCTAssertFalse(ConversationExporter.makeMarkdown(for: chat, options: .init()).contains("Private unselected prompt"))
        XCTAssertNotEqual(ConversationExporter.exportTitle(chat, selectedIDs: [message.id]), chat.title)
        chat.setFolderTag("Private folder")
        for asPDF in [false, true] {
            let batch = BatchArchiveExporter.makeConversationsMarkdown(conversations: [chat], forPDF: asPDF, options: options)
            XCTAssertFalse(batch.contains("Private unselected prompt"))
            XCTAssertFalse(batch.contains("Private folder"))
            XCTAssertTrue(batch.contains("Selected answer"))
        }
    }
    func testSelectedMarkdownPDFAndImageShareTheActiveBranchScope() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let chat = Conversation(title: "Scoped export", systemPrompt: "hidden directive")
        context.insert(chat)
        let messages = (0..<15).map { index in
            ChatMessage(role: .assistant, content: "selected body \(index)", reasoningContent: "hidden reasoning", sortIndex: index)
        }
        for message in messages { message.conversation = chat }
        chat.messages = messages
        messages[2].assistanceMetadata.groupReplyToExcerpt = "hidden quote"
        try context.save()
        let ids = Set(messages.dropFirst(2).map(\.id))
        var options = ConversationExporter.Options(messageIDs: ids)

        let markdown = ConversationExporter.makeMarkdown(for: chat, options: options)
        XCTAssertTrue(markdown.contains("selected body 2"))
        XCTAssertFalse(markdown.contains("selected body 0"))
        XCTAssertFalse(markdown.contains("hidden"))
        let url = try await ConversationExporter.writePDFFile(for: chat, options: options)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pdfText = try XCTUnwrap(PDFDocument(url: url)?.string)
        XCTAssertTrue(pdfText.contains("selected body 2"))
        XCTAssertFalse(pdfText.contains("hidden"))
        XCTAssertFalse(pdfText.contains("selected body 0"))
        let image = ConversationExporter.shareCardContent(for: chat, selectedIDs: ids)
        XCTAssertEqual(image.entries.map(\.message.id), messages.suffix(12).map(\.id))
        XCTAssertEqual(image.omittedEarlier, 1)
        XCTAssertEqual(image.truncatedCount, 0)

        options.includesSystemPrompt = true
        options.includesReasoning = true
        options.includesReferences = true
        let full = ConversationExporter.makeMarkdown(for: chat, options: options)
        for text in ["hidden directive", "hidden reasoning", "hidden quote"] { XCTAssertTrue(full.contains(text)) }
        XCTAssertTrue(ConversationExporter.makeMarkdown(for: chat).contains("selected body 0"))
    }

    func testBatchPreviewProtectsEachTranscriptAndHonorsExplicitOptionsInBothFormats() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var ids = Set<UUID>()
        for index in 1...2 {
            let chat = Conversation(title: "Chat \(index)", systemPrompt: "private directive")
            context.insert(chat)
            let message = ChatMessage(role: .assistant, content: "Body \(index)", reasoningContent: "private reasoning")
            message.assistanceMetadata.groupReplyToExcerpt = "private reference"
            message.conversation = chat
            context.insert(message)
            ids.insert(chat.id)
        }
        try context.save()
        for asPDF in [false, true] {
            let plain = try await BatchArchiveExporter.writePreview(ids: ids, container: container, asPDF: asPDF)
            defer { try? FileManager.default.removeItem(at: plain.deletingLastPathComponent()) }
            let full = try await BatchArchiveExporter.writePreview(ids: ids, container: container, asPDF: asPDF, options: .archive)
            defer { try? FileManager.default.removeItem(at: full.deletingLastPathComponent()) }
            XCTAssertNotEqual(plain.deletingLastPathComponent(), full.deletingLastPathComponent())
            for (url, includesExtras) in [(plain, false), (full, true)] {
                let text = asPDF ? try XCTUnwrap(PDFDocument(url: url)?.string) : try String(contentsOf: url, encoding: .utf8)
                for index in 1...2 { XCTAssertTrue(text.contains("Body \(index)")) }
                for extra in ["private directive", "private reasoning", "private reference"] {
                    XCTAssertEqual(text.contains(extra), includesExtras, extra)
                }
            }
        }
    }

    func testImageCountsOnlyOmittedEligibleMessagesAndTruncatedVisibleBodies() throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let chat = Conversation(title: "Image selection")
        container.mainContext.insert(chat)
        let messages = (0..<16).map { ChatMessage(role: .user, content: "Message \($0)", sortIndex: $0) }
        for message in messages { message.conversation = chat }
        chat.messages = messages
        let boundary = String(repeating: "👩🏽‍💻", count: 900)
        for index in [0, 1, 8, 10] { messages[index].content = boundary + "!" }
        messages[2].content = ""
        messages[7].content = "  " + boundary + "\n"
        try container.mainContext.save()

        let selected = Set(messages.dropFirst().map(\.id))
        let card = ConversationExporter.shareCardContent(for: chat, selectedIDs: selected)
        XCTAssertEqual(card.entries.map(\.message.id), messages.suffix(12).map(\.id))
        XCTAssertEqual(card.omittedEarlier, 2)
        XCTAssertEqual(card.truncatedCount, 2)
        XCTAssertEqual(card.entries.first { $0.message.id == messages[7].id }?.text, boundary)
        XCTAssertEqual(card.entries.first { $0.message.id == messages[8].id }?.text, boundary + "…")
        XCTAssertNotNil(card.notice)

        let shortSelection = ConversationExporter.shareCardContent(for: chat, selectedIDs: [messages[2].id, messages[7].id])
        XCTAssertEqual(shortSelection.entries.count, 1)
        XCTAssertNil(shortSelection.notice)
    }
}
