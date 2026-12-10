import os
import SwiftData
import XCTest
@testable import iOSBox

private actor FeedFixture {
    private var replies: [String]
    private var requests: [URLRequest] = []
    init(_ replies: [String]) { self.replies = replies }
    var sent: [URLRequest] { requests }
    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.resourceUnavailable) }
        let body = replies.removeFirst()
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
        return (Data(body.utf8), response)
    }
}

@MainActor
final class GroupPersonaTests: XCTestCase {
    private let address = "https://blog.example.org/people/feed.xml"

    private func container() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    private func makeChat(_ context: ModelContext, feed: PersonaFeed? = nil) throws -> (Conversation, ProviderConfig) {
        let provider = ProviderConfig(name: "Fixture", protocolType: .openAICompatible, baseURL: "http://127.0.0.1:11434/v1",
                                      iconSymbol: "cpu", accentHex: "#333333", isEnabled: true,
                                      models: [ModelSpec(id: "one", displayName: "One"), ModelSpec(id: "two", displayName: "Two")])
        let targets = provider.enabledModels.map { provider.makeTarget(for: $0) }
        var member = GroupMember(name: "阿青", rolePrompt: "园丁", target: targets[0])
        member.persona = GroupPersona(materials: [PersonaMaterial(title: "园艺随笔", text: "雨后的苔藓像一封绿信。")], feeds: feed.map { [$0] } ?? [])
        let other = GroupMember(name: "小林", rolePrompt: "读者", target: targets[1])
        let chat = Conversation(title: "花园", primaryTarget: targets[0])
        chat.assistanceSettings = AssistanceSettings(isGroupMode: true, groupMembers: [member, other], groupSpeakingMode: .roundRobin)
        context.insert(provider)
        context.insert(chat)
        try context.save()
        return (chat, provider)
    }

    func testPlainBackupRedactsPersonaMaterialURLsWithoutRemovingText() throws {
        let store = try container()
        let (chat, _) = try makeChat(store.mainContext)
        var member = chat.groupMembers[0]
        member.persona?.materials[0].url = URL(string: "https://example.org/private/article?token=fixture")
        chat.assistanceSettings.groupMembers[0] = member
        var archive = try BackupService.makeArchive(context: store.mainContext)
        archive.personaProfiles = [member]

        archive.removePrivateSubscriptionURLs()

        let profileMaterial = try XCTUnwrap(archive.personaProfiles?.first?.persona?.materials.first)
        let roomMaterial = try XCTUnwrap(archive.conversations.first?.assistanceSettings?.groupMembers.first?.persona?.materials.first)
        XCTAssertNil(profileMaterial.url)
        XCTAssertNil(roomMaterial.url)
        XCTAssertEqual(profileMaterial.text, member.persona?.materials.first?.text)
        XCTAssertEqual(roomMaterial.text, member.persona?.materials.first?.text)
        let redacted = try XCTUnwrap(archive.conversations.first?.assistanceSettings?.groupMembers.first)
        XCTAssertEqual(redacted.preservingRedactedFeedAddresses(from: member).persona?.materials.first?.url,
                       member.persona?.materials.first?.url)
        var intentionallyRemoved = member
        intentionallyRemoved.persona?.materials[0].url = nil
        intentionallyRemoved.persona?.materials[0].urlRedacted = nil
        XCTAssertNil(intentionallyRemoved.preservingRedactedFeedAddresses(from: member).persona?.materials.first?.url)

        archive.personaProfiles = nil
        archive.conversations[0].updatedAt = chat.updatedAt.addingTimeInterval(60)
        archive.conversations[0].assistanceSettings?.groupMembers[0].name = "Updated"
        _ = try BackupService.apply(.full(archive), to: store.mainContext)
        XCTAssertEqual(chat.groupMembers[0].persona?.materials.first?.url, member.persona?.materials.first?.url)
    }

    func testChatImportSeparatesSimilarNamesAndSupportsStructuredExports() throws {
        let text = """
        [09:30] 阿青：你好
        阿青姐：这是别人的私信
        阿青 2026-04-02 09:31:07
        园子开花了
        昨天种的
        小林 2026-04-02 09:32:00
        不属于阿青
        2026-04-02 09:33 阿青: 再见
        """
        XCTAssertEqual(try PersonaMaterials.chatText(text, speaker: " 阿青 "), "你好\n园子开花了\n昨天种的\n再见")
        let json = #"{"messages":[{"from":"阿青","text":["春天",{"type":"bold","text":"来了"}]},{"from":"小林","text":"他人文字"}]}"#
        XCTAssertEqual(try PersonaMaterials.chatText(json, speaker: "阿青"), "春天来了")
        XCTAssertThrowsError(try PersonaMaterials.chatText(json, speaker: "阿"))
        XCTAssertThrowsError(try PersonaMaterials.chatText(text, speaker: " "))
        let raw = #"[{"sender":"阿青","content":"另一种导出"}]"#
        XCTAssertEqual(try PersonaMaterials.chatText(raw, speaker: "阿青"), "另一种导出")
    }

    func testFileImportReadsUTF16AndRejectsOversizedInput() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try XCTUnwrap("阿青：春天".data(using: .utf16)).write(to: path)
        XCTAssertEqual(try PersonaMaterials.readFile(path), "阿青：春天")
        try Data(repeating: 65, count: URLReader.maximumBytes + 1).write(to: path)
        XCTAssertThrowsError(try PersonaMaterials.readFile(path))
    }

    func testReferenceBudgetIncludesRelevantChinesePassagesAndMultipleWorks() throws {
        let intro = String(repeating: "天", count: 2_400)
        let first = PersonaMaterial(title: "日记", text: intro + "\n春雨和苔藓")
        let second = PersonaMaterial(title: "随笔", text: "春雨中的新芽")
        let block = try XCTUnwrap(PersonaMaterials.referenceBlock([first, second], topic: "春雨过后苔藓如何"))
        XCTAssertTrue(block.contains("春雨和苔藓"))
        XCTAssertTrue(block.contains("春雨中的新芽"))
        XCTAssertLessThan(block.count, 2_400)
        XCTAssertNil(PersonaMaterials.referenceBlock([], topic: "春雨"))
    }

    func testRoundRobinSendsOnlyBoundMaterialsAndMarksSplitBubblesAndRetry() async throws {
        let store = try container(), context = store.mainContext
        let (chat, provider) = try makeChat(context)
        let capture = OSAllocatedUnfairLock(initialState: [LLMChatRequest]())
        let engine = ChatRuntime(stream: { request in
            capture.withLock { $0.append(request) }
            return AsyncThrowingStream { stream in
                stream.yield(.contentDelta("先去看看。\n\n晚点带一把小铲子。"))
                stream.yield(.done)
                stream.finish()
            }
        })
        XCTAssertEqual(engine.turns.sendUserMessage(text: "春天了，聊聊花园。", attachments: [], in: chat, providers: [provider], context: context), .sent)
        await waitForIdle(engine, id: chat.id)
        let requests = capture.withLock { $0 }
        XCTAssertEqual(requests.map(\.modelID), ["one", "two"])
        for request in requests {
            let content = request.messages.map(\.content).joined()
            XCTAssertEqual(content.contains("雨后的苔藓像一封绿信"), request.modelID == "one")
            XCTAssertFalse(request.systemPrompt.contains("雨后的苔藓像一封绿信"))
        }
        let replies = chat.sortedMessages.filter { $0.role == .assistant }
        let marked = replies.filter { $0.modelID == "one" }
        XCTAssertEqual(marked.count, 2)
        XCTAssertTrue(marked.allSatisfy { $0.assistanceMetadata.isPersonaSimulation })
        XCTAssertTrue(replies.filter { $0.modelID == "two" }.allSatisfy { !$0.assistanceMetadata.isPersonaSimulation })
        let first = try XCTUnwrap(marked.first)
        XCTAssertTrue(try XCTUnwrap(first.assistanceMetadata.groupSpeakerDisplayTitle).contains("AI"))
        let samples = try XCTUnwrap(first.assistanceMetadata.personaExcerpts)
        XCTAssertEqual(samples, [PersonaExcerpt(source: "园艺随笔", excerpt: "雨后的苔藓像一封绿信。")])
        XCTAssertTrue(marked.allSatisfy { $0.assistanceMetadata.personaExcerpts == samples })
        XCTAssertTrue(replies.filter { $0.modelID == "two" }.allSatisfy { $0.assistanceMetadata.personaExcerpts == nil })
        let override = try XCTUnwrap(chat.groupMembers.last?.target)
        engine.turns.regenerate(assistantMessage: first, overrideTarget: override, in: chat, providers: [provider], context: context)
        await waitForIdle(engine, id: chat.id)
        let last = try XCTUnwrap(capture.withLock { $0.last })
        XCTAssertNil(first.assistanceMetadata.personaExcerpts)
        XCTAssertEqual(first.assistanceMetadata.revisions.first?.personaExcerpts, samples)
        XCTAssertEqual(last.modelID, "two")
        XCTAssertTrue(last.systemPrompt.contains("AI 模拟"))
        XCTAssertFalse(last.messages.map(\.content).joined().contains("雨后的苔藓像一封绿信"))
        XCTAssertTrue(first.assistanceMetadata.isPersonaSimulation)
        engine.mutations.selectRevision(index: 0, for: first, context: context)
        XCTAssertTrue(first.assistanceMetadata.isPersonaSimulation)
        engine.mutations.selectRevision(index: 1, for: first, context: context)
        XCTAssertTrue(first.assistanceMetadata.isPersonaSimulation)
    }

    private func waitForIdle(_ engine: ChatRuntime, id: UUID) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.sessions.isGenerating(in: id), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(15)) }
        XCTAssertFalse(engine.sessions.isGenerating(in: id))
    }

    func testMixedFeedDatesSortStablyWithoutLosingUndatedEntries() async throws {
        let source = [("u1", ""), ("old", "2025-01-10T00:00:00Z"),
                      ("tieA", "2025-01-12T00:00:00Z"), ("u2", "not-a-date"),
                      ("new", "2025-02-01T00:00:00Z"), ("tieB", "2025-01-12T00:00:00Z")]
        let entries = source.map { id, date in
            "<entry><title>\(id)</title><link href='/\(id)'/><published>\(date)</published></entry>"
        }.joined()
        let fixture = FeedFixture(["<feed>\(entries)</feed>"])
        let reader = PersonaFeedReader(fetch: { try await fixture.fetch($0) })
        let result = try await reader.blogEntries(at: XCTUnwrap(URL(string: address)))
        XCTAssertEqual(result.items.map(\.title), ["new", "tieA", "tieB", "old", "u1", "u2"])
    }

    func testFeedSelectionRevealsAllParsedItemsLocallyButNeverExceedsParserCap() async throws {
        let cap = SubscriptionFeedParser.maximumParsedItems
        let rows = (0..<(cap + 5)).map {
            "<item><title>\($0)</title><link>https://blog.example.org/post/\($0)</link></item>"
        }.joined()
        let fixture = FeedFixture(["<rss><channel>\(rows)</channel></rss>"])
        let reader = PersonaFeedReader(fetch: { try await fixture.fetch($0) })
        let result = try await reader.blogEntries(at: XCTUnwrap(URL(string: address)))
        XCTAssertEqual(result.items.count, cap)
        var picker = PersonaFeedSelection(items: result.items)
        XCTAssertEqual(picker.visibleItems.count, 20)
        XCTAssertTrue(picker.hasMore)
        for _ in 0..<cap { picker.showMore() }
        XCTAssertFalse(picker.hasMore)
        XCTAssertEqual(picker.visibleItems.map(\.title), (0..<cap).map { String($0) })
        let sent = await fixture.sent
        XCTAssertEqual(sent.count, 1)
        let freshPicker = PersonaFeedSelection(items: Array(result.items.prefix(3)))
        XCTAssertEqual(freshPicker.visibleItems.count, 3)
        XCTAssertFalse(freshPicker.hasMore)
    }

    func testRSSDiscoveryAndAtomRelativeLinksKeepOriginalAttribution() async throws {
        let home = "<html><head><link href='../feed.xml' type='application/atom+xml' rel='alternate'></head></html>"
        let atom = """
        <feed xmlns="http://www.w3.org/2005/Atom" xml:base="https://blog.example.org/posts/"><entry>
        <id>tag:author,1</id><title>花开</title><link rel="alternate" href="one"/>
        <summary type="html">&lt;p&gt;摘录&lt;/p&gt;</summary><published>2026-04-02T10:30:00Z</published></entry></feed>
        """
        let fixture = FeedFixture([home, atom])
        let reader = PersonaFeedReader(fetch: { try await fixture.fetch($0) })
        let blog = try await reader.blogEntries(at: XCTUnwrap(URL(string: "https://blog.example.org/author/home")))
        XCTAssertEqual(blog.url.absoluteString, "https://blog.example.org/feed.xml")
        let entry = try XCTUnwrap(blog.items.first)
        XCTAssertEqual(entry.url.absoluteString, "https://blog.example.org/posts/one")
        XCTAssertEqual(entry.excerpt, "摘录")
        XCTAssertNotNil(entry.published)
        let requests = await fixture.sent
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        XCTAssertThrowsError(try SubscriptionFeedParser.parse(Data("<html/>".utf8), url: entry.url))
    }

    func testLegacyFeedIsInertAndOldMessagesAndMaterialsSurviveRestore() throws {
        let store = try container(), context = store.mainContext
        let legacy: [String: Any] = ["id": UUID().uuidString, "kind": "blog", "address": address,
                                     "enabled": true, "checkpoint": ["recentIDs": ["old-article"]]]
        let source = try JSONDecoder().decode(PersonaFeed.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(source.address, address)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        XCTAssertEqual(saved["enabled"] as? Bool, false)
        XCTAssertNil(saved["checkpoint"])

        let (chat, _) = try makeChat(context, feed: source)
        let notice = GroupSourceNotice(memberName: "阿青", title: "文章 2", url: try XCTUnwrap(URL(string: "https://blog.example.org/posts/2")), published: nil)
        let message = ChatMessage(role: .system, content: notice.body, sortIndex: 0)
        message.assistanceMetadata.sourceNotice = notice
        context.insert(message)
        message.conversation = chat
        try context.save()
        let current = chat.groupMembers[0]
        var archive = try BackupService.makeArchive(context: context)
        let exported = try XCTUnwrap(archive.conversations.first?.assistanceSettings?.groupMembers.first?.persona)
        XCTAssertEqual(exported.materials, current.persona?.materials)
        XCTAssertEqual(exported.feeds, [source])
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "", drafts: nil)
        try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: "restore-fixture", to: file)
        let reopened = try FugueV2Packager.readStreamingArchiveFile(at: file, password: "restore-fixture")
        XCTAssertEqual(reopened.archive.conversations.first?.assistanceSettings?.groupMembers.first?.persona?.feeds, [source])
        XCTAssertEqual(reopened.archive.conversations.first?.messages.first?.assistanceMetadata?.sourceNotice, notice)
        archive.conversations[0].assistanceSettings = chat.assistanceSettings
        archive.conversations[0].updatedAt = chat.updatedAt.addingTimeInterval(60)
        let data = try BackupService.encode(archive)
        let decoded = try BackupService.decode(data)
        let second = try container()
        _ = try BackupService.apply(decoded, to: second.mainContext)
        let restored = try XCTUnwrap(second.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(restored.groupMembers[0].persona?.materials, current.persona?.materials)
        XCTAssertEqual(restored.groupMembers[0].persona?.feeds[0].address, "")
        XCTAssertEqual(restored.messages.first?.assistanceMetadata.sourceNotice?.title, "文章 2")
        _ = try BackupService.apply(decoded, to: context)
        XCTAssertEqual(chat.groupMembers[0].persona?.feeds.first, current.persona?.feeds.first)
        var oldMember = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        oldMember.removeValue(forKey: "persona")
        let old = try JSONDecoder().decode(GroupMember.self, from: JSONSerialization.data(withJSONObject: oldMember))
        XCTAssertNil(old.persona)
    }

    func testRetiredGroupFeedHasNoBackgroundRefreshCapability() {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertFalse(permitted?.contains { $0.hasSuffix(".persona-refresh") } == true)
        XCTAssertFalse((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("fetch") == true)
    }

    func testManualArticleDiscoveryRequiresSameOrigin() async throws {
        let base = try XCTUnwrap(URL(string: "https://blog.example.org/author/home"))

        // Cross-origin <link> is skipped in favor of a same-origin feed link.
        let mixedHTML = """
        <html><head>
        <link rel="alternate" type="application/rss+xml" href="https://tracker.evil.example/rss.xml">
        <link rel="alternate" type="application/atom+xml" href="/atom.xml">
        </head></html>
        """
        XCTAssertEqual(
            SubscriptionFeedParser.discover(in: mixedHTML, at: base)?.absoluteString,
            "https://blog.example.org/atom.xml"
        )

        // Page advertising ONLY a cross-origin feed must fail without fetching the third-party host.
        let crossOriginOnly = """
        <html><head>
        <link rel="alternate" type="application/rss+xml" href="https://tracker.evil.example/rss.xml">
        </head></html>
        """
        XCTAssertNil(SubscriptionFeedParser.discover(in: crossOriginOnly, at: base))
        let crossFixture = FeedFixture([crossOriginOnly])
        let crossReader = PersonaFeedReader(fetch: { try await crossFixture.fetch($0) })
        do {
            _ = try await crossReader.blogEntries(at: base)
            XCTFail("Expected invalidFeed for cross-origin-only discovery")
        } catch let err as PersonaError {
            XCTAssertEqual(err, .invalidFeed)
        }
        let crossSent = await crossFixture.sent
        XCTAssertEqual(crossSent.count, 1)
        XCTAssertEqual(crossSent.first?.url?.host, "blog.example.org")
    }
}
