import XCTest
import SwiftData
import UIKit
import os
@testable import iOSBox
import FugueCore

@MainActor
final class ChatPerformanceRegressionTests: XCTestCase {
    func testBlankOpeningRecoversOnceOnlyAfterLayoutAndNeverMovesAVisibleRow() {
        let position = TimelineReadingPosition()
        let anchor = UUID()
        position.messageID = anchor
        XCTAssertNil(position.recoverBlankOpening(after: 0))
        position.viewportHeight = 544.5
        position.setVisible(anchor, true)
        XCTAssertNil(position.recoverBlankOpening(after: 0))
        position.setVisible(anchor, false)
        XCTAssertEqual(position.recoverBlankOpening(after: 0), 1)
        XCTAssertNil(position.recoverBlankOpening(after: 0))
        XCTAssertNil(position.recoverBlankOpening(after: 1))
        XCTAssertEqual(position.messageID, anchor)
        // A separate, explicit return to the latest reply can recover again.
        XCTAssertEqual(position.recoverBlankOpening(after: 2), 3)
        XCTAssertNil(position.recoverBlankOpening(after: 3))
    }

    func testReadingAnchorUsesPageOrderAndSurvivesTemporaryEmptyViewport() {
        let rows = (0..<5).map { ChatMessage(role: .user, content: "Prompt \($0)", sortIndex: $0) }
        let position = TimelineReadingPosition()
        for index in [4, 2, 1, 0] { position.setVisible(rows[index].id, true) }
        position.rememberTopRow(in: rows[1...])
        XCTAssertEqual(position.messageID, rows[1].id)
        position.setVisible(rows[1].id, false)
        position.rememberTopRow(in: rows[1...])
        XCTAssertEqual(position.messageID, rows[2].id)
        for index in [2, 4] { position.setVisible(rows[index].id, false) }
        position.rememberTopRow(in: rows[1...])
        XCTAssertEqual(position.messageID, rows[2].id)
        position.setVisible(rows[3].id, true)
        XCTAssertEqual(position.messageID, rows[2].id)
        position.rememberTopRow(in: rows[1...])
        XCTAssertEqual(position.messageID, rows[3].id)
    }

    func testTimelineCallbacksStayCurrentAndRespectRevocation() {
        let relay = TimelineActionRelay()
        var calls: [String] = []
        var actions = MessageRowActions()
        actions.onQuote = { calls.append("first " + $0) }
        actions.onToggleBookmark = { calls.append("first bookmark") }
        let first = relay.bind(actions)
        let availability = relay.availability
        first.onQuote?("段落")
        actions.onQuote = { calls.append("second " + $0) }
        actions.onToggleBookmark = { calls.append("second bookmark") }
        _ = relay.bind(actions)
        XCTAssertEqual(relay.availability, availability)
        first.onQuote?("更新")
        first.onToggleBookmark?()
        let disabled = relay.bind(MessageRowActions())
        XCTAssertNotEqual(relay.availability, availability)
        XCTAssertNil(disabled.onQuote)
        XCTAssertNil(disabled.onToggleBookmark)
        first.onQuote?("不可用")
        first.onToggleBookmark?()
        let enabled = relay.bind(actions)
        enabled.onToggleBookmark?()
        XCTAssertEqual(calls, ["first 段落", "second 更新", "second bookmark", "second bookmark"])
    }

    func testTimelineRowReusesOnlyUnchangedInputsAndRoutesCurrentActions() {
        let relay = TimelineActionRelay()
        let first = ChatMessage(role: .assistant, sortIndex: 1)
        let second = ChatMessage(role: .assistant, sortIndex: 2)
        let conversationID = UUID()
        var actions = MessageRowActions()
        var quotes: [String] = []
        actions.onQuote = { quotes.append("old " + $0) }
        var siblings = [first, second]
        var targets: [ResolvedModelTarget] = []
        var prompt = false
        func input(_ message: ChatMessage, in id: UUID) -> TimelineActionRelay.Input {
            relay.input(message: message, siblings: siblings, targets: targets, actions: actions,
                        conversationID: id, showsPromptActions: prompt)
        }

        let original = input(first, in: conversationID)
        for update in 1...15 {
            actions.onQuote = { quotes.append("\(update) " + $0) }
            XCTAssertTrue(input(first, in: conversationID) === original)
        }
        first.content = "new text"
        XCTAssertEqual(original.message.content, first.content)
        original.actions.onQuote?("text")
        actions.onQuote = nil
        let disabled = input(first, in: conversationID)
        XCTAssertFalse(disabled === original)
        XCTAssertNil(disabled.actions.onQuote)
        original.actions.onQuote?("disabled")
        XCTAssertEqual(quotes, ["15 text"])

        actions.onToggleBookmark = {}
        _ = relay.bind(actions)
        let rebound = input(first, in: conversationID)
        XCTAssertNotNil(rebound.actions.onToggleBookmark)
        XCTAssertFalse(rebound === disabled)

        siblings.reverse()
        let reordered = input(first, in: conversationID)
        XCTAssertFalse(reordered === rebound)
        prompt = true
        let editable = input(first, in: conversationID)
        XCTAssertFalse(editable === reordered)
        targets = [ResolvedModelTarget(providerID: UUID(), providerName: "Fixture", protocolType: .openAICompatible,
                                       modelID: "sample", modelDisplayName: "Sample", accentHex: "#123456",
                                       supportsVision: false, supportsReasoning: false)]
        let withTarget = input(first, in: conversationID)
        XCTAssertFalse(withTarget === editable)
        let replacement = ChatMessage(role: .assistant, sortIndex: 1)
        replacement.id = first.id
        let replaced = input(replacement, in: conversationID)
        XCTAssertFalse(replaced === withTarget)
        XCTAssertTrue(replaced.message === replacement)
        let next = input(second, in: conversationID)
        XCTAssertFalse(next === replaced)
        XCTAssertFalse(next === input(second, in: UUID()))
    }

    func testReplyMeasurementsTrackExactWidthAndRestyledText() {
        final class CountingView: UITextView {
            var requests = 0
            override func sizeThatFits(_ size: CGSize) -> CGSize {
                requests += 1
                return super.sizeThatFits(size)
            }
        }
        let text = String(repeating: "山路", count: 48)
        let paragraph = SelectableReplyText(
            AttributedString(text), size: 17, serif: false, lineSpacing: 4, weight: .regular, color: .label,
            followUp: ReplySelectionContext(selection: ReplyTextSelection(), quote: { _ in })
        )
        let coordinator = paragraph.makeCoordinator()
        let view = CountingView()
        view.isScrollEnabled = false
        coordinator.replaceText(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 17)]), in: view)
        let initial = coordinator.measuredSize(of: view, width: 321)
        let wide = coordinator.measuredSize(of: view, width: 492.5)
        XCTAssertLessThan(wide.height, initial.height)
        let count = view.requests
        XCTAssertEqual(coordinator.measuredSize(of: view, width: 321), initial)
        XCTAssertEqual(view.requests, count)
        _ = coordinator.measuredSize(of: view, width: 321.5)
        XCTAssertGreaterThan(view.requests, count)
        coordinator.replaceText(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 26)]), in: view)
        XCTAssertGreaterThan(coordinator.measuredSize(of: view, width: 321).height, initial.height)
    }

    func testReplyReserveOnlyHandsOutFreshBlankViews() async throws {
        let reserve = ReplyTextReserve()
        XCTAssertFalse(reserve.hasPrepared)
        XCTAssertNil(reserve.take())
        await reserve.prepare()
        await reserve.prepare()
        XCTAssertTrue(reserve.hasPrepared)
        let views = try (0..<4).map { _ in try XCTUnwrap(reserve.take()) }
        XCTAssertEqual(Set(views.map(ObjectIdentifier.init)).count, 4)
        XCTAssertNil(reserve.take())
        for view in views {
            XCTAssertTrue(view.text.isEmpty)
            XCTAssertNil(view.delegate)
            XCTAssertFalse(view.isEditable)
            XCTAssertTrue(view.isSelectable)
            XCTAssertFalse(view.isScrollEnabled)
        }
        views[0].text = "旧段落"
        let cancelled = Task { await reserve.prepare() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(reserve.take())
        await reserve.prepare()
        let next = try XCTUnwrap(reserve.take())
        XCTAssertTrue(next.text.isEmpty)
        XCTAssertFalse(views.contains { $0 === next })
    }

    func testReplyDisplayTickCancelsAndFiresOnlyOnce() async throws {
        var calls = 0
        let cancelled = ReplyDisplayTick { XCTFail("A row that disappeared must not mount its actions") }
        cancelled.cancel()
        let tick = ReplyDisplayTick { calls += 1 }
        defer { tick.cancel() }
        for _ in 0..<60 where calls == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 1)
    }

    func testDraftPresenceOnlyInvalidatesOnContentTransitions() {
        let draft = ChatDraftState(id: UUID(), store: ChatDraftStore(directory: URL.temporaryDirectory))
        draft.load()
        draft.text = "草稿"
        let changed = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking { draft.hasContent && draft.canSend } onChange: {
            changed.withLock { $0 = true }
        }
        draft.text.append(String(repeating: "续写", count: 5_000))
        XCTAssertFalse(changed.withLock { $0 })
        draft.text = " \n\t\u{3000}"
        XCTAssertTrue(changed.withLock { $0 })
        for value in ["", " ", "\r\n", "\u{200B}", "\u{00A0}", " 👩🏽‍💻 ", "x\u{0301}"] {
            draft.text = value
            let expected = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            XCTAssertEqual(draft.hasContent, expected)
            XCTAssertEqual(draft.canSend, expected)
        }
        draft.text = ""
        draft.quotedText = "出处"
        XCTAssertTrue(draft.hasContent)
        XCTAssertFalse(draft.canSend)
    }

    func testComposerBoundsUseGraphemeClustersAndRejectEmailMentions() {
        let token = String(repeating: "👩🏽‍💻", count: 24)
        let long = String(repeating: "长", count: 50_000)
        XCTAssertTrue(ComposerBarView.estimatesImmediately(String(repeating: token, count: 4)))
        XCTAssertFalse(ComposerBarView.estimatesImmediately(String(repeating: token, count: 4) + "字"))
        XCTAssertEqual(ComposerBarView.mentionQuery(in: long + " @" + token), token)
        XCTAssertEqual(ComposerBarView.mentionQuery(in: "@"), "")
        XCTAssertNil(ComposerBarView.mentionQuery(in: "user@" + token))
        XCTAssertNil(ComposerBarView.mentionQuery(in: "@" + token + "字"))
        XCTAssertNil(ComposerBarView.mentionQuery(in: "@a b"))
        XCTAssertNil(ComposerBarView.mentionQuery(in: long))
    }

    func testUnpersistedCaptionIDsKeepTimelineStorageUntilTheyMatch() {
        let chat = Conversation()
        let message = ChatMessage(role: .user, content: "问题")
        chat.messages = [message]
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let unknown = UUID()
        let unchanged = snapshot.hiding([unknown])
        snapshot.activeMessages.withUnsafeBufferPointer { original in
            unchanged.activeMessages.withUnsafeBufferPointer { other in
                XCTAssertEqual(original.baseAddress, other.baseAddress)
            }
        }
        XCTAssertTrue(snapshot.hiding([unknown, message.id]).activeMessages.isEmpty)
    }

    private func milliseconds(_ work: () -> Void) -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        work()
        return (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    /// Log repeatable device-local baselines without imposing machine-specific timing thresholds.
    func testLongConversationTimelineCosts() throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        for count in [1_000, 4_000] {
            let chat = Conversation(title: "Timeline benchmark")
            let history = (0..<count).map { index in
                ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant,
                            content: "Message \(index)", sortIndex: index,
                            createdAt: Date(timeIntervalSince1970: Double(index)))
            }
            chat.messages = history
            container.mainContext.insert(chat)
            try container.mainContext.save()
            let session = ConversationSession(conversationID: chat.id)
            let target = history[count / 2].id
            var cold: [Double] = [], warm: [Double] = [], anchored: [Double] = []
            var visible = 0
            for _ in 0..<5 {
                session.invalidateTimelineSnapshot()
                cold.append(milliseconds {
                    visible = session.snapshot(for: chat, hiddenCallIDs: []).activeMessages.count
                })
                XCTAssertEqual(visible, count)
                history[count - 1].content.append(".")
                warm.append(milliseconds {
                    visible = session.snapshot(for: chat, hiddenCallIDs: []).windowedEntries().count
                })
                XCTAssertEqual(visible, 60)
                anchored.append(milliseconds {
                    visible = session.snapshot(for: chat, hiddenCallIDs: [])
                        .windowedEntries(.startingAt(target)).count
                })
                XCTAssertEqual(visible, 60)
            }
            print("QUALITY timeline \(count) cold_ms \(cold.sorted()[2]) warm_ms \(warm.sorted()[2]) anchor_ms \(anchored.sorted()[2])")
        }
    }

    func testTimelineWindowFindsEveryComparisonMemberAndExcludesHiddenVoiceTurns() throws {
        let chat = Conversation()
        let group = UUID()
        let history = (0..<90).map { index in
            ChatMessage(role: .assistant, comparisonGroupID: (3...4).contains(index) ? group : nil,
                        sortIndex: index, createdAt: .distantPast)
        }
        chat.messages = history
        let session = ConversationSession(conversationID: chat.id)
        let secondID = history[4].id
        func first(_ hidden: Set<UUID> = []) -> UUID? {
            session.snapshot(for: chat, hiddenCallIDs: hidden)
                .windowedEntries(.startingAt(secondID)).first?.id
        }
        XCTAssertEqual(first(), secondID)
        XCTAssertEqual(session.snapshot(for: chat, hiddenCallIDs: []).scrollAnchor(for: secondID), secondID.uuidString)
        XCTAssertEqual(first([secondID]), history[30].id)
        XCTAssertNil(session.snapshot(for: chat, hiddenCallIDs: [secondID]).scrollAnchor(for: secondID))
        XCTAssertEqual(first(), secondID)
        history[4].comparisonGroupID = nil
        XCTAssertEqual(first(), secondID)
        history[4].sortIndex = 89
        XCTAssertNotEqual(first(), secondID)
    }

    func testHistoryPagesReachBothEndsWithOverlapAndStayBounded() throws {
        let chat = Conversation()
        let history = (0..<207).map { ChatMessage(role: .user, sortIndex: $0) }
        chat.messages = history
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let size = ConversationTimelineSnapshot.pageSize
        var page = snapshot.windowedEntries()
        XCTAssertEqual(page.last?.id, history.last?.id)
        while page.startIndex > 0 {
            let previous = page
            let edge = try XCTUnwrap(previous.first?.id)
            page = snapshot.windowedEntries(.endingAt(edge))
            XCTAssertEqual(page.count, size)
            XCTAssertTrue(page.indices.contains(previous.startIndex))
            guard page.startIndex < previous.startIndex else { return XCTFail("Earlier page did not advance") }
        }
        XCTAssertEqual(page.first?.id, history.first?.id)
        while page.endIndex < history.count {
            let previous = page
            let edge = try XCTUnwrap(previous.last?.id)
            page = snapshot.windowedEntries(.startingAt(edge))
            XCTAssertEqual(page.count, size)
            XCTAssertTrue(page.indices.contains(previous.endIndex - 1))
            guard page.endIndex > previous.endIndex else { return XCTFail("Later page did not advance") }
        }
        XCTAssertEqual(page.last?.id, history.last?.id)
        XCTAssertEqual(snapshot.windowedEntries(.startingAt(history[100].id)).startIndex, 100)
        XCTAssertEqual(snapshot.windowedEntries(.endingAt(UUID())).startIndex, history.count - size)
    }

    func testOpeningPageStaysStillDuringAppendAndExpandsAtItsUpperEdge() throws {
        let chat = Conversation()
        let messages = (0..<100).map { ChatMessage(role: .user, sortIndex: $0) }
        chat.messages = messages
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let opening = snapshot.windowedEntries().suffix(ConversationTimelineSnapshot.openingPageSize)
        let first = try XCTUnwrap(opening.first?.id)
        let last = try XCTUnwrap(opening.last?.id)

        chat.messages.append(ChatMessage(role: .assistant, sortIndex: 100))
        let updated = ConversationTimelineSnapshot(for: chat)
        XCTAssertEqual(updated.windowedEntries(.readingOpeningPage(first)).map(\.id), opening.map(\.id))
        let expanded = updated.windowedEntries(.endingAt(last))
        XCTAssertEqual(expanded.count, ConversationTimelineSnapshot.pageSize)
        XCTAssertEqual(expanded.suffix(opening.count).map(\.id), opening.map(\.id))
    }

    func testOpeningMeasurementIsBoundedAndStableAcrossFirstDrag() throws {
        let chat = Conversation()
        let table = String(repeating: "| 测点 | 记录 | 高度 | 距离 |\n", count: 60)
        chat.messages = (0..<1002).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant,
                        content: "山路记录",
                        sortIndex: index)
        }
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let opening = snapshot.windowedEntries().suffix(ConversationTimelineSnapshot.openingPageSize)
        let first = try XCTUnwrap(opening.first)
        let reading = snapshot.windowedEntries(.readingOpeningPage(first.id))
        XCTAssertTrue(ConversationTimelineSnapshot.hasCompactOpening(opening))
        XCTAssertTrue(ConversationTimelineSnapshot.hasCompactOpening(reading))
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(snapshot.extendingOpeningPage(reading)))
        first.content = table
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(reading))
        first.content = "段落一\n段落二"
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(reading))
        first.content = "山路记录"
        first.isStreaming = true
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(reading))
        first.isStreaming = false
        first.attachmentCount = 1
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(reading))
        first.attachmentCount = 0
        first.reasoningContent = String(repeating: "山", count: 4096)
        XCTAssertFalse(ConversationTimelineSnapshot.hasCompactOpening(reading))
    }

    func testProgressiveOpeningKeepsEveryVisibleRowWhileNewRepliesArrive() throws {
        let chat = Conversation()
        chat.messages = (0..<1002).map { ChatMessage(role: .user, sortIndex: $0) }
        var snapshot = ConversationTimelineSnapshot(for: chat)
        var visible = snapshot.windowedEntries().suffix(ConversationTimelineSnapshot.openingPageSize)
        XCTAssertEqual(visible.count, 24)
        let last = try XCTUnwrap(visible.last?.id)

        for expected in [42, 60] {
            let before = visible.map(\.id)
            let first = try XCTUnwrap(visible.first?.id)
            chat.messages.append(ChatMessage(role: .assistant, sortIndex: chat.messages.count))
            snapshot = ConversationTimelineSnapshot(for: chat)
            let frozen = snapshot.windowedEntries(.readingOpeningPage(first), openingLimit: visible.count)
            XCTAssertEqual(frozen.map(\.id), before)
            visible = snapshot.extendingOpeningPage(frozen)
            XCTAssertEqual(visible.count, expected)
            XCTAssertEqual(visible.suffix(before.count).map(\.id), before)
            XCTAssertEqual(visible.last?.id, last)
        }
        XCTAssertEqual(visible.map(\.id), snapshot.windowedEntries(.endingAt(last)).map(\.id))
        XCTAssertEqual(snapshot.extendingOpeningPage(visible).map(\.id), visible.map(\.id))
        XCTAssertEqual(snapshot.windowedEntries().last?.id, chat.messages.last?.id)
    }

    func testStreamingParagraphShapes() {
        for chunks in [500, 1_000, 2_000, 4_000] {
            for (shape, piece) in [("long", "abcdefgh"), ("paragraph", "abcdef\n\n")] {
                var samples: [Double] = []
                for _ in 0..<3 {
                    let slot = StreamingSlotState(messageID: UUID(), conversationID: UUID())
                    samples.append(milliseconds {
                        for _ in 0..<chunks { slot.appendContent(piece) }
                    })
                    XCTAssertEqual(slot.currentStagedContent.utf8.count, chunks * 8)
                    slot.cancelAndDetach()
                }
                print("QUALITY stream \(shape) \(chunks) median_ms \(samples.sorted()[1])")
            }
        }
    }

    func testLinearReplyFinishesWithoutHistoryReconciliation() {
        for n in [100, 1_000, 10_000] {
            let chat = Conversation(title: "Short plain text")
            var history = (0..<n).map { index in
                ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, content: "synthetic short message",
                            sortIndex: index)
            }
            chat.messages = history
            chat.recomputeSummary()
            var samples: [Double] = []
            for _ in 0..<5 {
                let count = history.count
                let user = ChatMessage(role: .user, content: "new question", sortIndex: count)
                let reply = ChatMessage(role: .assistant, sortIndex: count + 1)
                history.append(contentsOf: [user, reply])
                chat.messages = history
                reply.conversation = chat
                XCTAssertTrue(chat.summarizeLinearAppend(user: user, reply: reply, previousCount: count))
                reply.content = "new answer"
                var finished = false
                samples.append(milliseconds { finished = chat.finishLinearAppend(reply: reply) })
                XCTAssertTrue(finished)
            }
            XCTAssertEqual(chat.messageCount, n + 10)
            XCTAssertEqual(chat.lastMessagePreview, "new answer")
            print("QUALITY summary \(n) median_ms \(samples.sorted()[2])")
        }
    }
}
