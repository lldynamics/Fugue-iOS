import AVFoundation
import Foundation
import XCTest
@testable import iOSBox
import FugueCore
import FuguePersistence

final class ReaderVoicePadEfficiencyTests: XCTestCase {
    private let volumeID = UUID()

    // MARK: - In-Book Search

    func testLongBookLineKeepsBoundedContextAndExactUTF16Location() throws {
        let prefix = "前一段\n" + String(repeating: "🌧️", count: 1_000)
        let chapters = [BookChapter(title: "夜雨", text: prefix + "灯塔" + String(repeating: "雨", count: 8_000))]
        let result = try BookInTextSearch.search(query: "灯塔", volumeID: volumeID, bookTitle: "海边",
                                                 chapters: chapters, throughChapter: nil)
        let hit = try XCTUnwrap(result.matches.first)
        XCTAssertEqual(hit.utf16Offset, prefix.utf16.count)
        XCTAssertEqual(hit.citation.excerpt, String(prefix.suffix(48)) + "灯塔" + String(repeating: "雨", count: 120))
        XCTAssertEqual(hit.citation.utf16Offset, prefix.dropLast(48).utf16.count)
        XCTAssertTrue(hit.before.hasPrefix("…"))
        XCTAssertTrue(hit.after.hasSuffix("…"))
        XCTAssertTrue(try BookReadingPage.make(chapters: chapters, preferred: 0, citation: hit.citation).located)
    }

    func testInBookSearchFindsMultipleMatchesAndRoundTripsWithReadingPage() throws {
        let chapters = [
            BookChapter(title: "第一章 山雨", text: "清晨雾浓。\n旧桥旁立着一块石碑，旧桥南侧有茶摊。"),
            BookChapter(title: "第二章 归途", text: "CAFÉ 在山谷口。傍晚我们再次经过旧桥。")
        ]

        let result = try BookInTextSearch.search(
            query: "旧桥",
            volumeID: volumeID,
            bookTitle: "山路手记",
            chapters: chapters,
            throughChapter: nil
        )
        XCTAssertFalse(result.truncated)
        XCTAssertEqual(result.matches.count, 3)
        XCTAssertEqual(result.matches.map(\.chapterIndex), [0, 0, 1])

        for match in result.matches {
            let page = try BookReadingPage.make(chapters: chapters, preferred: 0, citation: match.citation)
            XCTAssertTrue(page.located, "Expected citation to locate for match \(match.id)")
            XCTAssertEqual(page.chapterIndex, match.chapterIndex)
            XCTAssertTrue(page.paragraphs.contains { $0.highlight != nil })
        }

        let cafe = try BookInTextSearch.search(
            query: "cafe",
            volumeID: volumeID,
            bookTitle: "山路手记",
            chapters: chapters,
            throughChapter: nil
        )
        XCTAssertEqual(cafe.matches.count, 1)
        XCTAssertEqual(cafe.matches[0].matched, "CAFÉ")
    }

    func testInBookSearchRespectsThroughChapterAndTruncationLimit() throws {
        let chapters = [
            BookChapter(title: "序", text: "线索一：灯塔。线索二：灯塔。"),
            BookChapter(title: "终章", text: "真相揭晓：灯塔守夜人。")
        ]

        let bounded = try BookInTextSearch.search(
            query: "灯塔",
            volumeID: volumeID,
            bookTitle: "海雾",
            chapters: chapters,
            throughChapter: 0
        )
        XCTAssertEqual(bounded.matches.count, 2)
        XCTAssertTrue(bounded.matches.allSatisfy { $0.chapterIndex == 0 })

        let limited = try BookInTextSearch.search(
            query: "灯塔",
            volumeID: volumeID,
            bookTitle: "海雾",
            chapters: chapters,
            throughChapter: nil,
            maxMatches: 2
        )
        XCTAssertEqual(limited.matches.count, 2)
        XCTAssertTrue(limited.truncated)
    }

    func testInBookSearchSupportsCASManifest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CASBlobStore(rootDirectory: root)
        let manifest = try BookChapterCASHelper.shardChapters([
            BookChapter(title: "一", text: "风吹过晒茶的竹匾。"),
            BookChapter(title: "二", text: "夜里听见竹匾被收进檐下。")
        ], into: store)

        let result = try BookInTextSearch.search(
            query: "竹匾",
            volumeID: volumeID,
            bookTitle: "茶事",
            manifest: manifest,
            throughChapter: nil,
            store: store
        )
        XCTAssertEqual(result.matches.count, 2)
        let page = try BookReadingPage.make(manifest: manifest, preferred: 0, citation: result.matches[1].citation, store: store)
        XCTAssertTrue(page.located)
        XCTAssertEqual(page.chapterIndex, 1)
    }

    @MainActor
    func testParagraphMatchingNotesMatchesByOffsetAndSubstring() {
        let paragraph = BookReadingPage.Paragraph(
            id: 0,
            text: "山径转折处能看见旧桥和溪水。",
            utf16Offset: 10,
            highlight: nil,
            endsCitation: false
        )
        let inside = ReadingAnnotation(ReadingAnnotation.Snapshot(
            id: UUID(),
            volumeID: volumeID,
            bookTitle: "山路",
            chapterTitle: "一",
            chapterIndex: 0,
            utf16Offset: 14,
            excerpt: "旧桥",
            note: "重要地标",
            updatedAt: .now
        ))
        let outside = ReadingAnnotation(ReadingAnnotation.Snapshot(
            id: UUID(),
            volumeID: volumeID,
            bookTitle: "山路",
            chapterTitle: "一",
            chapterIndex: 0,
            utf16Offset: 200,
            excerpt: "远山",
            note: "另一段",
            updatedAt: .now
        ))

        let matched = BookOriginalView.matchingNotes(for: paragraph, in: [inside, outside])
        XCTAssertEqual(matched.map(\.id), [inside.id])
    }

    // MARK: - SpeechService Mini Player & Playback Rate

    @MainActor
    func testSpeechPlaybackRateClampingAndPauseStateLifecycle() async {
        let speech = SpeechService.shared
        let originalRate = speech.playbackRate
        defer {
            speech.stopSpeaking()
            speech.setPlaybackRate(originalRate)
        }

        XCTAssertEqual(SpeechPlaybackRate.slow.next, .normal)
        XCTAssertEqual(SpeechPlaybackRate.normal.next, .fast)
        XCTAssertEqual(SpeechPlaybackRate.fast.next, .faster)
        XCTAssertEqual(SpeechPlaybackRate.faster.next, .slow)

        for rate in SpeechPlaybackRate.allCases {
            let mapped = rate.utteranceRate(base: AVSpeechUtteranceDefaultSpeechRate)
            XCTAssertGreaterThanOrEqual(mapped, AVSpeechUtteranceMinimumSpeechRate)
            XCTAssertLessThanOrEqual(mapped, AVSpeechUtteranceMaximumSpeechRate)
        }

        let started = expectation(description: "cloud tts started")
        let chatID = UUID()
        let msgID = UUID()
        speech.toggleSpeaking(
            messageID: msgID,
            text: "**你好**，这是一段测试朗读。",
            conversationID: chatID,
            cloudSynthesizer: { _ in
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
                return Data()
            }
        )
        await fulfillment(of: [started], timeout: 3)

        XCTAssertEqual(speech.speakingMessageID, msgID)
        XCTAssertEqual(speech.speakingConversationID, chatID)
        XCTAssertTrue(speech.speakingPreviewText.contains("你好"))
        XCTAssertFalse(speech.isPaused)

        speech.togglePauseSpeaking()
        XCTAssertTrue(speech.isPaused)

        speech.setPlaybackRate(.fast)
        XCTAssertEqual(speech.playbackRate, .fast)

        speech.togglePauseSpeaking()
        XCTAssertFalse(speech.isPaused)

        speech.stopSpeaking()
        XCTAssertNil(speech.speakingMessageID)
        XCTAssertNil(speech.speakingConversationID)
        XCTAssertEqual(speech.speakingPreviewText, "")
        XCTAssertFalse(speech.isPaused)
    }

    // MARK: - iPad Command Palette & Composer Keyboard Navigation

    @MainActor
    func testCommandPaletteMatchesFullSettingsDirectoryCatalog() {
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "").isEmpty)
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "   ").isEmpty)

        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "MCP").contains { $0.destination == .mcpServers })
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "测速").contains { $0.destination == .modelBenchmark })
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "任务组").contains { $0.destination == .scheduledTaskGroups })
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "WebDAV").contains { $0.destination == .webDAV })
        XCTAssertTrue(PadCommandPaletteSheet.matchingSettingsItems(for: "账本").contains { $0.destination == .usageLedger })
    }

    func testComposerPopoverNavigationWrapsAndClampsSafely() {
        XCTAssertEqual(ComposerPopoverNavigation.clamped(5, count: 3), 2)
        XCTAssertEqual(ComposerPopoverNavigation.clamped(-1, count: 3), 0)
        XCTAssertEqual(ComposerPopoverNavigation.clamped(2, count: 0), 0)

        XCTAssertEqual(ComposerPopoverNavigation.step(current: 0, delta: 1, count: 4), 1)
        XCTAssertEqual(ComposerPopoverNavigation.step(current: 3, delta: 1, count: 4), 0)
        XCTAssertEqual(ComposerPopoverNavigation.step(current: 0, delta: -1, count: 4), 3)
        XCTAssertEqual(ComposerPopoverNavigation.step(current: 2, delta: -1, count: 0), 0)
    }

    // MARK: - Custom Slash Commands

    func testLongestValidTriggerIsReachableInBothComposers() throws {
        let maxLength = String(repeating: "a", count: 24)
        let trigger = try XCTUnwrap(SlashPromptCommand.normalizedCommand(maxLength))
        XCTAssertTrue(SlashPromptCommand.isCommandQuery(trigger))
        XCTAssertFalse(SlashPromptCommand.isCommandQuery(trigger + "b"))
        XCTAssertFalse(SlashPromptCommand.isCommandQuery("/a\nb"))
        XCTAssertNil(SlashPromptCommand.normalizedCommand(maxLength + "b"))
    }

    @MainActor
    func testCustomCommandRenameNeverOverwritesAnotherTemplate() throws {
        let suiteName = "slash-rename-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CustomSlashCommandStore(defaults: defaults)
        let first = try XCTUnwrap(store.upsert(command: "first", title: "One", template: "one"))
        let second = try XCTUnwrap(store.upsert(command: "second", title: "Two", template: "two"))
        let original = store.commands
        XCTAssertNil(store.upsert(id: first.id, command: "/SECOND", title: "New", template: "changed"))
        XCTAssertNil(store.upsert(id: second.id, command: "first", title: "New", template: "changed"))
        XCTAssertNil(store.upsert(command: "first", title: "New", template: "changed"))
        XCTAssertEqual(store.commands, original)
        XCTAssertEqual(CustomSlashCommandStore(defaults: defaults).commands, original)
        let renamed = try XCTUnwrap(store.upsert(id: first.id, command: "third", title: "Three", template: "three"))
        XCTAssertEqual(renamed.id, first.id)
        XCTAssertEqual(store.commands, [second, renamed])
    }

    @MainActor
    func testCustomSlashCommandStorePersistsOverridesAndProtectsClear() throws {
        let suiteName = "slash-commands-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(SlashPromptCommand.normalizedCommand("Review-CN"), "/review-cn")
        XCTAssertEqual(SlashPromptCommand.normalizedCommand("/MyCmd"), "/mycmd")
        XCTAssertNil(SlashPromptCommand.normalizedCommand("has space"))
        XCTAssertNil(SlashPromptCommand.normalizedCommand("a/b"))
        XCTAssertNil(SlashPromptCommand.normalizedCommand("   "))

        let store = CustomSlashCommandStore(defaults: defaults)
        XCTAssertNil(store.upsert(command: "/clear", title: "Blocked", template: "nope"))

        let added = try XCTUnwrap(store.upsert(
            command: "brief",
            title: "技术简报",
            subtitle: "输出三段式结论",
            template: "今天是 {{date}}，请总结：\n\n"
        ))
        XCTAssertEqual(added.command, "/brief")
        XCTAssertTrue(added.isCustom)

        // Overriding a built-in command slug replaces it without duplicates.
        _ = try XCTUnwrap(store.upsert(
            command: "/summarize",
            title: "我的专属总结",
            template: "自定义总结模板："
        ))
        let summarizeMatches = store.allCommands.filter { $0.command == "/summarize" }
        XCTAssertEqual(summarizeMatches.count, 1)
        XCTAssertEqual(summarizeMatches.first?.title, "我的专属总结")

        // Reloading from UserDefaults retains saved commands.
        let reloaded = CustomSlashCommandStore(defaults: defaults)
        XCTAssertEqual(reloaded.commands.count, 2)
        XCTAssertEqual(SlashCommandPopover.matches(for: "/brief", store: reloaded).first?.title, "技术简报")

        reloaded.delete(id: added.id)
        XCTAssertEqual(reloaded.commands.count, 1)
    }

    // MARK: - Prompt Collapse, Send Review Policy, and SavedLibrary Pagination

    func testUserPromptCollapsePolicyRespectsLengthAndLineThresholds() {
        XCTAssertFalse(UserPromptCollapsePolicy.shouldCollapse("简短问题"))
        XCTAssertFalse(UserPromptCollapsePolicy.shouldCollapse(String(repeating: "a", count: 480)))
        XCTAssertTrue(UserPromptCollapsePolicy.shouldCollapse(String(repeating: "a", count: 481)))
        XCTAssertFalse(UserPromptCollapsePolicy.shouldCollapse((1...10).map { "line \($0)" }.joined(separator: "\n")))
        XCTAssertTrue(UserPromptCollapsePolicy.shouldCollapse((1...11).map { "line \($0)" }.joined(separator: "\n")))
    }

    func testSendReviewPolicyTiersRoutineVsHighRiskTriggers() {
        var routine = SendReviewPolicy.Input(
            force: false,
            action: .send,
            hasTurnBudget: false,
            hasProjectSpendingLimit: false,
            hasMonthlyBudgetLimit: true,
            hasTools: false,
            usesSearch: false,
            usesNativeGrounding: false,
            hasIncludedMemories: true,
            hasKnowledge: true,
            attachmentCount: 1,
            quoteCount: 1,
            targetCount: 1,
            hasRouteNotice: false,
            hasCustomHistorySelection: false,
            skipRoutineSendReview: false
        )

        // Default strict mode always reviews routine triggers.
        XCTAssertTrue(SendReviewPolicy.requiresReview(routine) { false })

        // Opt-in streamlined mode skips routine triggers when no spending alert fires.
        routine.skipRoutineSendReview = true
        XCTAssertFalse(SendReviewPolicy.requiresReview(routine) { false })

        // Still reviews when a spending alert (budget warning / 3x spike) fires.
        XCTAssertTrue(SendReviewPolicy.requiresReview(routine) { true })

        // High-risk triggers always review even in streamlined mode.
        for mutate: (inout SendReviewPolicy.Input) -> Void in [
            { $0.force = true },
            { $0.action = .retry },
            { $0.usesSearch = true },
            { $0.usesNativeGrounding = true },
            { $0.hasTools = true },
            { $0.targetCount = 2 },
            { $0.hasTurnBudget = true },
            { $0.hasRouteNotice = true }
        ] {
            var variant = routine
            mutate(&variant)
            XCTAssertTrue(SendReviewPolicy.requiresReview(variant) { false })
        }
    }

    func testSavedLibraryFilterAndPaginationStepCleanly() {
        let noteItem = SavedLibraryItem(note: ReadingAnnotation.Snapshot(
            id: UUID(),
            volumeID: volumeID,
            bookTitle: "山路",
            chapterTitle: "一",
            chapterIndex: 0,
            utf16Offset: 0,
            excerpt: "石桥",
            note: "批注",
            updatedAt: .now
        ))
        XCTAssertTrue(SavedLibraryFilter.all.matches(noteItem))
        XCTAssertTrue(SavedLibraryFilter.bookNotes.matches(noteItem))
        XCTAssertFalse(SavedLibraryFilter.chatBookmarks.matches(noteItem))

        XCTAssertEqual(SavedLibraryPagination.nextLimit(current: 60, total: 150), 120)
        XCTAssertEqual(SavedLibraryPagination.nextLimit(current: 120, total: 150), 150)
    }

    // MARK: - Workspace Presets & Queued Follow-Up

    @MainActor
    func testWorkspacePresetStopsMatchingAfterChangingAnyAppliedToggle() throws {
        let suiteName = "workspace-overrides-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppPreferences(defaults: defaults)
        for preset in WorkspaceExperiencePreset.allCases {
            for key in ["home.showShortcuts", "home.showFiles"] {
                preset.apply(to: preferences, defaults: defaults)
                defaults.set(!defaults.bool(forKey: key), forKey: key)
                XCTAssertNil(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults), "\(preset) / \(key)")
            }
        }
        WorkspaceExperiencePreset.lightChat.apply(to: preferences, defaults: defaults)
        preferences.moduleUsageTabEnabled = true
        XCTAssertNil(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults))
    }

    @MainActor
    func testWorkspaceExperiencePresetsApplyAndMatchCleanly() throws {
        let suiteName = "workspace-presets-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppPreferences(defaults: defaults)

        WorkspaceExperiencePreset.lightChat.apply(to: preferences, defaults: defaults)
        XCTAssertTrue(preferences.simpleDailyMode)
        XCTAssertFalse(preferences.moduleUsageTabEnabled)
        XCTAssertEqual(defaults.string(forKey: "home.focus"), HomeFocus.conversations.rawValue)
        XCTAssertTrue(defaults.bool(forKey: "home.hideLearning"))
        XCTAssertEqual(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults), .lightChat)

        WorkspaceExperiencePreset.deepReading.apply(to: preferences, defaults: defaults)
        XCTAssertFalse(preferences.simpleDailyMode)
        XCTAssertTrue(preferences.moduleBookFriendsEnabled)
        XCTAssertEqual(defaults.string(forKey: "home.focus"), HomeFocus.reading.rawValue)
        XCTAssertFalse(defaults.bool(forKey: "home.hideLearning"))
        XCTAssertEqual(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults), .deepReading)

        WorkspaceExperiencePreset.fullWorkbench.apply(to: preferences, defaults: defaults)
        XCTAssertFalse(preferences.simpleDailyMode)
        XCTAssertTrue(preferences.moduleBookFriendsEnabled)
        XCTAssertTrue(preferences.moduleUsageTabEnabled)
        XCTAssertEqual(defaults.string(forKey: "home.focus"), HomeFocus.work.rawValue)
        XCTAssertEqual(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults), .fullWorkbench)

        // Custom divergence clears exact preset match.
        preferences.simpleDailyMode = true
        XCTAssertNil(WorkspaceExperiencePreset.matching(preferences: preferences, defaults: defaults))
    }

    @MainActor
    func testDeferredSendOnlyMatchesTheOriginalConversationAndUnchangedDraft() {
        let id = UUID()
        let draft = ChatDraftState(id: id, store: ChatDraftStore(directory: URL.temporaryDirectory))
        draft.text = "Continue"
        let pending = PendingComposerSend(conversationID: id, draft: draft)
        XCTAssertEqual(pending, PendingComposerSend(conversationID: id, draft: draft))
        XCTAssertNotEqual(pending, PendingComposerSend(conversationID: UUID(), draft: draft))
        draft.text += " with edits"
        XCTAssertNotEqual(pending, PendingComposerSend(conversationID: id, draft: draft))
        draft.text = "Continue"
        draft.quotedText = "another passage"
        XCTAssertNotEqual(pending, PendingComposerSend(conversationID: id, draft: draft))
        draft.quotedText = nil
        draft.requestOptions.useSearch = true
        XCTAssertNotEqual(pending, PendingComposerSend(conversationID: id, draft: draft))
    }

    func testQueuedFollowUpGuardBlocksOnStopErrorBackgroundOrLock() {
        XCTAssertTrue(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true,
            wasManuallyStopped: false,
            latestReplyHasError: false,
            canSend: true,
            isAppActive: true,
            isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: false, wasManuallyStopped: false, latestReplyHasError: false,
            canSend: true, isAppActive: true, isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true, wasManuallyStopped: true, latestReplyHasError: false,
            canSend: true, isAppActive: true, isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true, wasManuallyStopped: false, latestReplyHasError: true,
            canSend: true, isAppActive: true, isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true, wasManuallyStopped: false, latestReplyHasError: false,
            canSend: false, isAppActive: true, isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true, wasManuallyStopped: false, latestReplyHasError: false,
            canSend: true, isAppActive: false, isLocked: false
        ))
        XCTAssertFalse(QueuedFollowUpGuard.shouldAutoSend(
            wasQueued: true, wasManuallyStopped: false, latestReplyHasError: false,
            canSend: true, isAppActive: true, isLocked: true
        ))
    }

    // MARK: - Code/Table, PDF Jump & Model Capability Filter

    func testRequestingLineNumbersWhileWrappedAlwaysShowsThem() {
        for initiallyNumbered in [true, false] {
            var display = CodeBlockDisplayOptions(showLineNumbers: initiallyNumbered)
            display.wrapLines = true
            XCTAssertFalse(display.showsLineNumbers)
            display.wrapLines = false
            XCTAssertEqual(display.showsLineNumbers, initiallyNumbered)
            display.wrapLines = true
            display.toggleLineNumbers()
            XCTAssertTrue(display.showsLineNumbers)
            XCTAssertFalse(display.wrapLines)
            display.toggleLineNumbers()
            XCTAssertFalse(display.showsLineNumbers)
        }
    }

    func testCSVQuotesWindowsNewlinesAndKeepsNumericCellsNumeric() {
        let table = MarkdownTable(header: ["value"], alignments: [], rows: [
            ["first\r\nsecond"], ["\n  =1+2"], ["-12.5"]
        ])
        XCTAssertEqual(table.toCSV(), "value\n\"first\r\nsecond\"\n\"'\n  =1+2\"\n-12.5")
        XCTAssertTrue(table.toTSV().hasSuffix("\n-12.5"))
    }

    func testMarkdownTableCSVAndMarkdownExport() {
        let table = MarkdownTable(
            header: ["项目", "说明 | 备注", "金额"],
            alignments: [.leading, .center, .trailing],
            rows: [
                ["基础, \"A\"", "=SUM(A1:A2)", "42"],
                ["短行"]
            ]
        )

        let csv = table.toCSV()
        XCTAssertEqual(
            csv,
            "项目,说明 | 备注,金额\n\"基础, \"\"A\"\"\",'=SUM(A1:A2),42\n短行,,"
        )

        let markdown = table.toMarkdown()
        XCTAssertEqual(
            markdown,
            """
            | 项目 | 说明 \\| 备注 | 金额 |
            | --- | :---: | ---: |
            | 基础, "A" | =SUM(A1:A2) | 42 |
            | 短行 |  |  |
            """
        )
    }

    func testNativePDFPageJumpParserClampsAndNormalizesDigits() {
        XCTAssertEqual(NativePDFPageJumpParser.parsePageIndex("1", maxPage: 9), 0)
        XCTAssertEqual(NativePDFPageJumpParser.parsePageIndex("  １２ ", maxPage: 19), 11)
        // Clamps above anti-spoiler maxPage rather than bypassing it.
        XCTAssertEqual(NativePDFPageJumpParser.parsePageIndex("999", maxPage: 4), 4)
        XCTAssertNil(NativePDFPageJumpParser.parsePageIndex("0", maxPage: 9))
        XCTAssertNil(NativePDFPageJumpParser.parsePageIndex("-3", maxPage: 9))
        XCTAssertNil(NativePDFPageJumpParser.parsePageIndex("abc", maxPage: 9))
        XCTAssertNil(NativePDFPageJumpParser.parsePageIndex("   ", maxPage: 9))
    }

    func testModelPickerCapabilityFilterMatchesExpectedCapabilities() {
        var reasoningVision = ModelSpec(
            id: "claude-sonnet-4-5",
            displayName: "Claude Sonnet 4.5",
            supportsVision: true,
            supportsReasoning: true
        )
        reasoningVision.isStarred = true

        let textOnly = ModelSpec(
            id: "local-tiny-7b",
            displayName: "Local Tiny 7B",
            supportsVision: false,
            supportsReasoning: false
        )

        let baseURL = "https://api.anthropic.com/v1"
        XCTAssertTrue(ModelPickerCapabilityFilter.all.matches(spec: textOnly, providerBaseURL: baseURL))
        XCTAssertTrue(ModelPickerCapabilityFilter.reasoning.matches(spec: reasoningVision, providerBaseURL: baseURL))
        XCTAssertFalse(ModelPickerCapabilityFilter.reasoning.matches(spec: textOnly, providerBaseURL: baseURL))
        XCTAssertTrue(ModelPickerCapabilityFilter.vision.matches(spec: reasoningVision, providerBaseURL: baseURL))
        XCTAssertFalse(ModelPickerCapabilityFilter.vision.matches(spec: textOnly, providerBaseURL: baseURL))
        var reported = textOnly
        reported.reportedMedia = ModelMediaCapabilities(inputs: ["text"])
        XCTAssertFalse(ModelPickerCapabilityFilter.vision.matches(spec: reported, providerBaseURL: baseURL))
        reported.reportedMedia = ModelMediaCapabilities(inputs: ["text", "image"])
        XCTAssertTrue(ModelPickerCapabilityFilter.vision.matches(spec: reported, providerBaseURL: baseURL))
        XCTAssertTrue(ModelPickerCapabilityFilter.longContext.matches(spec: reasoningVision, providerBaseURL: baseURL))
        XCTAssertFalse(ModelPickerCapabilityFilter.longContext.matches(spec: textOnly, providerBaseURL: baseURL))
        XCTAssertTrue(ModelPickerCapabilityFilter.starred.matches(spec: reasoningVision, providerBaseURL: baseURL))
        XCTAssertFalse(ModelPickerCapabilityFilter.starred.matches(spec: textOnly, providerBaseURL: baseURL))
    }
}
