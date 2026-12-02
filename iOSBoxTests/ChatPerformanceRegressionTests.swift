import XCTest
@testable import iOSBox

@MainActor
final class ChatPerformanceRegressionTests: XCTestCase {
    private func milliseconds(_ work: () -> Void) -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        work()
        return (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    /// Log repeatable device-local baselines without imposing machine-specific timing thresholds.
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
