import Foundation
import Testing
import UIKit
@testable import iOSBox

/// Guards against UI regressions found in the Dec 10 visual review.
struct UIDesignRegressionTests {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftSources(in folders: [String]) throws -> [(path: String, text: String)] {
        var results: [(String, String)] = []
        for folder in folders {
            let base = repoRoot.appendingPathComponent(folder)
            guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                results.append((url.path.replacingOccurrences(of: repoRoot.path + "/", with: ""), try String(contentsOf: url, encoding: .utf8)))
            }
        }
        return results
    }

    @Test("Every literal SF Symbol name used in the app resolves on iOS")
    func literalSystemSymbolsExist() throws {
        let pattern = try NSRegularExpression(pattern: #"(?:systemImage|systemName|symbol):\s*"([a-z0-9]+(?:\.[a-z0-9]+)*)""#)
        var missing: [String] = []
        for (path, text) in try swiftSources(in: ["iOSBox", "iOSBoxWidgets", "iOSBoxShare"]) {
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let name = String(text[r])
                if UIImage(systemName: name) == nil {
                    missing.append("\(name) — \(path)")
                }
            }
        }
        #expect(missing.isEmpty, "Missing SF Symbols: \(missing.joined(separator: ", "))")
    }

    @Test("List previews strip Markdown markup")
    func markdownPreviewStripsMarkup() {
        #expect(MarkdownPreviewText.strip("**流式低内存管线**:") == "流式低内存管线:")
        #expect(MarkdownPreviewText.strip("## 标题 *重点* 与 `code`") == "标题 重点 与 code")
        #expect(MarkdownPreviewText.strip("- [x] 完成 [链接](https://example.com)") == "完成 链接")
        #expect(MarkdownPreviewText.strip("| 模型 | 速度 |") == "模型 · 速度")
        #expect(MarkdownPreviewText.strip("snake_case_name stays") == "snake_case_name stays")
        #expect(MarkdownPreviewText.strip("2 * 3 * 4") == "2 * 3 * 4")
        #expect(MarkdownPreviewText.firstLine(of: "```swift\nlet a = 1\n```\n\n---\n> 引用的**结论**") == "引用的结论")
        #expect(MarkdownPreviewText.firstLine(of: "```\nonly code\n```") == "only code")
    }

    @Test("Conversation previews are stored without Markdown")
    @MainActor
    func conversationPreviewStoresPlainText() throws {
        let chat = Conversation(title: "预览")
        let reply = ChatMessage(role: .assistant, content: "### **小结**\n正文")
        chat.messages = [reply]
        reply.conversation = chat
        chat.recomputeSummary()
        #expect(chat.lastMessagePreview == "小结")
    }
}
