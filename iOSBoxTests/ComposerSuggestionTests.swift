import XCTest
@testable import iOSBox

@MainActor
final class ComposerSuggestionTests: XCTestCase {
    private func context(id: UUID = UUID(), prompt: String = "For here or to go?") -> ComposerSuggestionContext {
        .init(conversationID: id, lines: [.init(id: UUID(), fromUser: false, text: prompt)])
    }

    func testRoleCorrectEnglishChoicesKeepGlossOutOfDraftText() async throws {
        let options = try await context().generate()
        XCTAssertEqual(options.map(\.text), ["For here, please.", "To go, please."])
        XCTAssertEqual(options.map(\.gloss), ["在这儿吃，谢谢。", "带走，谢谢。"])
    }

    func testLateResponsesRejectOtherChatsChangedTurnsEditedDraftAndAttachments() {
        let original = context()
        let request = ComposerSuggestionRequest(context: original)
        XCTAssertTrue(request.isCurrent(request, context: original, draft: "", hasAttachment: false))
        XCTAssertFalse(request.isCurrent(request, context: context(), draft: "", hasAttachment: false))
        XCTAssertFalse(request.isCurrent(request, context: context(id: original.conversationID), draft: "", hasAttachment: false))
        XCTAssertFalse(request.isCurrent(request, context: original, draft: "typed while loading", hasAttachment: false))
        XCTAssertFalse(request.isCurrent(request, context: original, draft: "", hasAttachment: true))
        XCTAssertFalse(request.isCurrent(nil, context: original, draft: "", hasAttachment: false))
        XCTAssertFalse(request.isCurrent(.init(context: original), context: original, draft: "", hasAttachment: false))
    }

    func testFallbackUsesConversationTopic() {
        let technical = context(prompt: "NAS 连不上 Google Drive").localFallback()
        let study = context(prompt: "这是一道语法练习").localFallback()
        XCTAssertEqual(technical.count, 2)
        XCTAssertEqual(study.count, 2)
        XCTAssertNotEqual(technical, study)
    }

    func testParserRejectsDuplicateOrMultilineDrafts() {
        XCTAssertNil(ComposerSuggestion.parse(#"[{"text":"same"},{"text":"SAME"}]"#))
        XCTAssertNil(ComposerSuggestion.parse(#"[{"text":"line\nline"},{"text":"second"}]"#))
        XCTAssertEqual(ComposerSuggestion.parse(#"[{"text":"First"},{"text":"Second","gloss":"第二个"},{"text":"Third"}]"#)?.map(\.text),
                       ["First", "Second"])
    }
}
