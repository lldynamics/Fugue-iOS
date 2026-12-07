import XCTest
import SwiftData
@testable import iOSBox

@MainActor
final class ChatPerformanceRegressionTests: XCTestCase {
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
                    visible = session.snapshot(for: chat, hiddenCallIDs: []).allEntries.count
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
        func first(_ hidden: Set<UUID> = []) -> String? {
            session.snapshot(for: chat, hiddenCallIDs: hidden)
                .windowedEntries(.startingAt(secondID)).first?.id
        }
        XCTAssertEqual(first(), "group-\(group.uuidString)")
        XCTAssertEqual(session.snapshot(for: chat, hiddenCallIDs: []).searchFocus(for: secondID)?.groupID, group)
        XCTAssertEqual(first([secondID]), history[30].id.uuidString)
        XCTAssertNil(session.snapshot(for: chat, hiddenCallIDs: [secondID]).searchFocus(for: secondID))
        XCTAssertEqual(first(), "group-\(group.uuidString)")
        history[4].comparisonGroupID = nil
        XCTAssertEqual(first(), secondID.uuidString)
        history[4].sortIndex = 89
        XCTAssertNotEqual(first(), secondID.uuidString)
    }

    func testHistoryPagesReachBothEndsWithOverlapAndStayBounded() throws {
        let chat = Conversation()
        let history = (0..<207).map { ChatMessage(role: .user, sortIndex: $0) }
        chat.messages = history
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let size = ConversationTimelineSnapshot.pageSize
        var page = snapshot.windowedEntries()
        XCTAssertEqual(page.last?.firstMessageID, history.last?.id)
        while page.startIndex > 0 {
            let previous = page
            let edge = try XCTUnwrap(previous.first?.firstMessageID)
            page = snapshot.windowedEntries(.endingAt(edge))
            XCTAssertEqual(page.count, size)
            XCTAssertTrue(page.indices.contains(previous.startIndex))
            guard page.startIndex < previous.startIndex else { return XCTFail("Earlier page did not advance") }
        }
        XCTAssertEqual(page.first?.firstMessageID, history.first?.id)
        while page.endIndex < history.count {
            let previous = page
            let edge = try XCTUnwrap(previous.last?.firstMessageID)
            page = snapshot.windowedEntries(.startingAt(edge))
            XCTAssertEqual(page.count, size)
            XCTAssertTrue(page.indices.contains(previous.endIndex - 1))
            guard page.endIndex > previous.endIndex else { return XCTFail("Later page did not advance") }
        }
        XCTAssertEqual(page.last?.firstMessageID, history.last?.id)
        XCTAssertEqual(snapshot.windowedEntries(.startingAt(history[100].id)).startIndex, 100)
        XCTAssertEqual(snapshot.windowedEntries(.endingAt(UUID())).startIndex, history.count - size)
    }

    func testOpeningPageStaysStillDuringAppendAndExpandsAtItsUpperEdge() throws {
        let chat = Conversation()
        let messages = (0..<100).map { ChatMessage(role: .user, sortIndex: $0) }
        chat.messages = messages
        let snapshot = ConversationTimelineSnapshot(for: chat)
        let opening = snapshot.windowedEntries().suffix(ConversationTimelineSnapshot.openingPageSize)
        let first = try XCTUnwrap(opening.first?.firstMessageID)
        let last = try XCTUnwrap(opening.last?.firstMessageID)

        chat.messages.append(ChatMessage(role: .assistant, sortIndex: 100))
        let updated = ConversationTimelineSnapshot(for: chat)
        XCTAssertEqual(updated.windowedEntries(.readingOpeningPage(first)).map(\.id), opening.map(\.id))
        let expanded = updated.windowedEntries(.endingAt(last))
        XCTAssertEqual(expanded.count, ConversationTimelineSnapshot.pageSize)
        XCTAssertEqual(expanded.suffix(opening.count).map(\.id), opening.map(\.id))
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
