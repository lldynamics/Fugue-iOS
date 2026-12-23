import Foundation
import SwiftData
import Testing
import UniformTypeIdentifiers
@testable import iOSBox
import FugueCore

@Suite("iPad Multi-Window Coordinator & Payloads")
@MainActor
struct MultiWindowCoordinatorTests {
    @Test("Window titles redact to neutral brand when privacy lock is active")
    func windowTitlePrivacyRedaction() {
        let normal = SceneWindowCoordinator.resolvedWindowTitle(
            rawTitle: "《远山夜航志》",
            rawSubtitle: "第 3 章 · 竹林听雨",
            privacyRedacted: false
        )
        #expect(normal.title == "《远山夜航志》")
        #expect(normal.subtitle == "第 3 章 · 竹林听雨")

        let redacted = SceneWindowCoordinator.resolvedWindowTitle(
            rawTitle: "私密体检报告分析",
            rawSubtitle: "敏感对话",
            privacyRedacted: true
        )
        #expect(redacted == .redactedFallback)
        #expect(redacted.subtitle == nil)

        let blank = SceneWindowCoordinator.resolvedWindowTitle(
            rawTitle: "   ",
            rawSubtitle: "  ",
            privacyRedacted: false
        )
        #expect(blank.title == String(localized: "夜奔"))
        #expect(blank.subtitle == nil)
    }

    @Test("Cross-window quote routing prioritizes companion chat, then bound knowledge, then most recent workspace")
    func quoteRoutingResolutionPriority() {
        let bookID = UUID()
        let companionID = UUID()
        let boundChatID = UUID()
        let otherChatID = UUID()

        let olderScene = UUID()
        let recentScene = UUID()
        let companionScene = UUID()
        let readerScene = UUID()

        let snapshots: [SceneWindowCoordinator.SceneSnapshot] = [
            .init(
                sceneKey: readerScene,
                role: .reader(volumeID: bookID),
                activeBookVolumeID: bookID,
                lastActiveAt: Date(timeIntervalSince1970: 500)
            ),
            .init(
                sceneKey: recentScene,
                role: .workspace,
                activeConversationID: otherChatID,
                lastActiveAt: Date(timeIntervalSince1970: 400)
            ),
            .init(
                sceneKey: olderScene,
                role: .workspace,
                activeConversationID: boundChatID,
                boundKnowledgeVolumeIDs: [bookID],
                lastActiveAt: Date(timeIntervalSince1970: 200)
            ),
            .init(
                sceneKey: companionScene,
                role: .workspace,
                activeConversationID: companionID,
                activeBookVolumeID: bookID,
                lastActiveAt: Date(timeIntervalSince1970: 100)
            )
        ]

        // 1. Companion chat open -> routes directly to companion scene even if older
        let direct = SceneWindowCoordinator.resolveQuoteTarget(
            volumeID: bookID,
            companionConversationID: companionID,
            preferredSourceConversationID: nil,
            snapshots: snapshots
        )
        #expect(direct.targetSceneKey == companionScene)
        #expect(direct.targetConversationID == companionID)

        // 2. Companion not open -> routes to workspace that has book bound as knowledge
        let withoutCompanion = snapshots.filter { $0.sceneKey != companionScene }
        let bound = SceneWindowCoordinator.resolveQuoteTarget(
            volumeID: bookID,
            companionConversationID: companionID,
            preferredSourceConversationID: nil,
            snapshots: withoutCompanion
        )
        #expect(bound.targetSceneKey == olderScene)
        #expect(bound.targetConversationID == boundChatID)

        // 3. Neither companion nor bound chat open -> routes to most recent workspace with companion target
        let onlyOther = withoutCompanion.filter { $0.sceneKey != olderScene }
        let fallback = SceneWindowCoordinator.resolveQuoteTarget(
            volumeID: bookID,
            companionConversationID: companionID,
            preferredSourceConversationID: nil,
            snapshots: onlyOther
        )
        #expect(fallback.targetSceneKey == recentScene)
        #expect(fallback.targetConversationID == companionID)

        // 4. Only reader open (no workspace) -> returns nil targetSceneKey so caller spawns new workspace
        let onlyReader = onlyOther.filter { $0.role != .workspace }
        let spawn = SceneWindowCoordinator.resolveQuoteTarget(
            volumeID: bookID,
            companionConversationID: companionID,
            preferredSourceConversationID: nil,
            snapshots: onlyReader
        )
        #expect(spawn.targetSceneKey == nil)
        #expect(spawn.targetConversationID == companionID)
    }

    @Test("Same-content workspace deduplication picks most recently active matching scene")
    func workspaceDeduplicationSelectsLatestMatchingScene() {
        let convID = UUID()
        let s1 = UUID()
        let s2 = UUID()
        let snapshots: [SceneWindowCoordinator.SceneSnapshot] = [
            .init(sceneKey: s1, role: .workspace, activeConversationID: convID, lastActiveAt: Date(timeIntervalSince1970: 10)),
            .init(sceneKey: s2, role: .workspace, activeConversationID: convID, lastActiveAt: Date(timeIntervalSince1970: 99))
        ]
        #expect(SceneWindowCoordinator.matchingWorkspaceSceneKey(forConversationID: convID, in: snapshots) == s2)
        #expect(SceneWindowCoordinator.matchingWorkspaceSceneKey(forConversationID: UUID(), in: snapshots) == nil)
    }

    @Test("Latest previewable artifact extractor skips streaming messages and non-previewable code blocks")
    func latestPreviewableArtifactExtraction() {
        let m1 = ChatMessage(
            role: .assistant,
            content: "Initial SVG:\n```svg\n<svg><circle r=\"10\"/></svg>\n```",
            sortIndex: 1
        )
        let m2 = ChatMessage(
            role: .assistant,
            content: "Updated HTML:\n```html\n<h1>Updated</h1>\n```\nAnd swift:\n```swift\nlet x = 1\n```",
            sortIndex: 2
        )
        let m3Streaming = ChatMessage(
            role: .assistant,
            content: "```svg\n<svg><rect/>\n```",
            isStreaming: true,
            sortIndex: 3
        )

        let picked = ArtifactWindowPayload.latestPreviewableArtifact(in: [m1, m2, m3Streaming])
        #expect(picked?.language.lowercased() == "html")
        #expect(picked?.code.contains("<h1>Updated</h1>") == true)
    }

    @Test("Cross-window drag envelope roundtrips reading citations and reply quotes while rejecting foreign JSON")
    func crossWindowDragPayloadEnvelopeRoundtrip() throws {
        let citation = ReadingCitation(
            KnowledgePassage(
                id: 1,
                volumeID: UUID(),
                documentTitle: "远山夜航志",
                sectionTitle: "第1章",
                excerpt: "夜色沿着河谷慢慢铺开。",
                chapterIndex: 0,
                utf16Offset: 12
            )
        )
        let encodedCitation = try CrossWindowDragPayload.readingCitation(citation).encodeEnvelope()
        #expect(CrossWindowDragPayload.decodeEnvelope(from: encodedCitation) == .readingCitation(citation))

        let reply = CrossWindowDragPayload.quotedReply(text: "按主题整理三个要点。", speaker: "Claude")
        let encodedReply = try reply.encodeEnvelope()
        #expect(CrossWindowDragPayload.decodeEnvelope(from: encodedReply) == reply)

        let foreignJSON = Data("{\"hello\":\"world\"}".utf8)
        #expect(CrossWindowDragPayload.decodeEnvelope(from: foreignJSON) == nil)
    }

    @Test("Repeated lifts keep the original paragraph available and distinguish equal text at different offsets")
    func readingParagraphDragKeepsOriginalCitation() async {
        let book = UUID()
        func paragraph(at offset: Int) -> ReadingCitation {
            ReadingCitation(KnowledgePassage(
                id: 1, volumeID: book, documentTitle: "山路手记", sectionTitle: "启程",
                excerpt: "山路从村口开始。", chapterIndex: 0, utf16Offset: offset
            ))
        }
        let source = ReadingParagraphDragSource()
        let first = paragraph(at: 0)
        let original = source.itemProvider(for: first)
        for _ in 0..<200 {
            #expect(source.itemProvider(for: first) === original)
        }
        #expect(await CrossWindowDragPayload.loadIfPresent(from: original) == .readingCitation(first))
        #expect(original.canLoadObject(ofClass: NSString.self))

        let next = paragraph(at: 40)
        let other = source.itemProvider(for: next)
        #expect(other !== original)
        #expect(await CrossWindowDragPayload.loadIfPresent(from: other) == .readingCitation(next))
        #expect(await CrossWindowDragPayload.loadIfPresent(from: original) == .readingCitation(first))

        other.suggestedName = nil
        let renewed = source.itemProvider(for: next)
        #expect(renewed !== other)
        #expect(await CrossWindowDragPayload.loadIfPresent(from: renewed) == .readingCitation(next))
    }

    @Test("Structured cross-window drops never load foreign JSON")
    func crossWindowDragUsesOnlyLocalCapability() async {
        let reply = CrossWindowDragPayload.quotedReply(text: "A reviewed quote", speaker: "Assistant")
        let local = reply.makeItemProvider()
        #expect(CrossWindowDragPayload.hasLocalPayload(from: local))
        #expect(await CrossWindowDragPayload.loadIfPresent(from: local) == reply)

        let foreign = NSItemProvider()
        foreign.suggestedName = "fugue-drag-\(UUID().uuidString)"
        foreign.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .all) { completion in
            Issue.record("Foreign JSON must not be loaded")
            completion(Data(), nil)
            return nil
        }
        #expect(!CrossWindowDragPayload.hasLocalPayload(from: foreign))
        #expect(await CrossWindowDragPayload.loadIfPresent(from: foreign) == nil)
    }

    @Test("Scene activity attaches stable targetContentIdentifier for deduplication")
    func sceneActivityTargetContentIdentifiers() {
        let convID = UUID()
        let convActivity = WorkspaceNavigation.makeSceneActivity(conversationID: convID, padSpace: .chat, title: "Test")
        #expect(convActivity.targetContentIdentifier == SceneContentTarget.conversation(convID))

        let bookID = UUID()
        let bookActivity = WorkspaceNavigation.makeSceneActivity(bookVolumeID: bookID, title: "Book")
        #expect(bookActivity.targetContentIdentifier == SceneContentTarget.book(bookID))

        let spaceActivity = WorkspaceNavigation.makeSceneActivity(padSpace: .bookshelf, title: "Shelf")
        #expect(spaceActivity.targetContentIdentifier == SceneContentTarget.padSpace(.bookshelf))
    }

    @Test("Settings search finds the same provider tools and sync destinations on both devices")
    func settingsDirectorySearchesSharedCatalog() {
        let retired = SettingsDirectory(providers: [], searchText: " R2 ")
        #expect(!retired.hasAnyDirectorySearchMatches)
        let tools = SettingsDirectory(providers: [], searchText: "MCP")
        #expect(tools.advancedItems.map(\.destination) == [.mcpServers])
        #expect(tools.usageAndBudgetItems.isEmpty)
        let search = SettingsDirectory(providers: [], searchText: "Tavily")
        #expect(search.advancedItems.map(\.destination) == [.webSearch])
        let benchmarking = SettingsDirectory(providers: [], searchText: "benchmark")
        #expect(benchmarking.advancedItems.map(\.destination) == [.modelBenchmark])
        #expect(benchmarking.usageAndBudgetItems.isEmpty)
        let budget = SettingsDirectory(providers: [], searchText: "budget")
        #expect(budget.usageAndBudgetItems.contains { $0.destination == .usageLedger })
        #expect(budget.advancedItems.isEmpty)
        #expect(SettingsDirectory.Destination(storageKey: "modelBenchmark") == .modelBenchmark)
        #expect(ConversationExportSheet.Format.allCases == [.markdown, .pdf])
        let missing = SettingsDirectory(providers: [], searchText: "unmatched-fixture")
        #expect(!missing.hasAnyDirectorySearchMatches)
    }

    @Test("PadSettingsSplitView.Destination storage keys roundtrip cleanly")
    func settingsDestinationStorageKeyRoundtrip() {
        let providerID = UUID()
        let samples: [PadSettingsSplitView.Destination] = [
            .overview,
            .provider(providerID),
            .appearance,
            .webDAV,
            .lab(.extract),
            .privacyLock,
            .about
        ]
        for item in samples {
            #expect(PadSettingsSplitView.Destination(storageKey: item.storageKey) == item)
        }
        #expect(PadSettingsSplitView.Destination(storageKey: "unknown") == nil)
        #expect(PadSettingsSplitView.Destination(storageKey: "lab:盲测题库") == nil)
    }
}
