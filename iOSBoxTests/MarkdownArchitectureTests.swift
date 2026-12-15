import Foundation
import SwiftUI
import Testing
@testable import iOSBox

@Suite("Markdown Rendering Architecture Tests", .serialized)
@MainActor
struct MarkdownArchitectureTests {

    @Test("Mixed table widths scale, stay bounded and keep rich cells on the inline path")
    func mixedTableLayout() {
        let table = MarkdownTable(header: ["站点", "编号"], alignments: [],
                                  rows: [["第499站"], ["A", "测点12", String(repeating: "W", count: 200)]])
        #expect(table.estimatedColumnWidths() == [62, 52, 240])
        #expect(table.estimatedColumnWidths(pointSize: 30) == [123, 104, 240])
        #expect(table.estimatedColumnWidths(minWidth: 55, maxWidth: 60) == [60, 55, 60])
        for text in ["", "第499站", "测点 12", "ABC", "511"] {
            #expect(MarkdownTable.isPlainCell(text))
        }
        for text in ["**标题**", "[1]", "$x$", "a_b", "A &amp; B", "https://example.com", "\\*"] {
            #expect(!MarkdownTable.isPlainCell(text))
        }
    }

    @Test("Table columns fill spare space and retain their natural widths in a narrow viewport")
    func tableColumnWidths() {
        let widths: [CGFloat] = [62, 52, 44, 44]
        let columns = MarkdownTableColumns(widths: widths, dividerWidth: 0.5)
        #expect(columns.minimumWidth == 283.5)
        for viewport: CGFloat in [0, 240, 283.5, 432, 533, 810] {
            let fitted = widths.indices.map { columns.width(of: $0, in: viewport) }
            #expect(fitted.reduce(0, +) + 81.5 == max(viewport, columns.minimumWidth))
            #expect(fitted[0] - fitted[1] == widths[0] - widths[1])
            if viewport <= columns.minimumWidth { #expect(fitted == widths) }
        }
        let single = MarkdownTableColumns(widths: [240], dividerWidth: 1)
        #expect(single.width(of: 0, in: 432) == 412)
    }

    @Test("Horizontal cues reflect visible edges even during bounce and resize")
    func horizontalCues() {
        let start = MarkdownScrollEdges(offset: -12, content: 680, viewport: 320)
        #expect(!start.leading && start.trailing)
        let middle = MarkdownScrollEdges(offset: 100, content: 680, viewport: 320)
        #expect(middle.leading && middle.trailing)
        let end = MarkdownScrollEdges(offset: 360, content: 680, viewport: 320)
        #expect(end.leading && !end.trailing)
        #expect(MarkdownScrollEdges(offset: 372, content: 680, viewport: 320) == end)
        #expect(MarkdownScrollEdges(offset: 360, content: 680, viewport: 720) == MarkdownScrollEdges())
        #expect(MarkdownScrollEdges(offset: 0, content: 320.5, viewport: 320) == MarkdownScrollEdges())
    }

    @Test("The rendered table can scroll to its last column and fits again after widening")
    func tableScrollRangeTracksViewport() async throws {
        let table = MarkdownTable(header: ["站点", "编号", "高度", "距离"], alignments: [],
                                  rows: [["第499站", "测点12", "511", "24"]])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }

        let host = UIHostingController(rootView: MarkdownTableView(table: table).environment(\.dynamicTypeSize, .large))
        host.safeAreaRegions = []
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)

        func scrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for child in view.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }
        func layout(width: CGFloat) async throws -> UIScrollView {
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: 240)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            await Task.yield()
            return try #require(scrollView(in: host.view))
        }

        let narrow = try await layout(width: 220)
        let overflow = narrow.contentSize.width - narrow.bounds.width
        #expect(overflow > 60)
        narrow.setContentOffset(CGPoint(x: overflow, y: 0), animated: false)
        #expect(abs(narrow.bounds.maxX - narrow.contentSize.width) < 1)
        let wide = try await layout(width: 472)
        #expect(abs(wide.contentSize.width - wide.bounds.width) < 1)
        #expect(abs(wide.contentOffset.x) < 1)
    }

    @Test("Only implicit numeric columns align right, without changing copied data")
    func inferredTableAlignment() {
        let lines = [
            "| 名称 | 数量 | 左 | 中 | 右 | 空 | 混合 | 缺列 |",
            "| --- | --- | :--- | :---: | ---: | --- | --- | --- |",
            "| A | -12.5 | 3 | 4 | 文本 | | 1 | 2 |",
            "| B | | 5 | 6 | 文本 | | 未知 |",
            "| C | 42 | 7 | 8 | 文本 | | 3 |"
        ]
        guard case .table(let table) = MarkdownTableParser.parseTable(
            lines: lines, from: 0, remainingCells: 64
        )?.block else {
            Issue.record("Expected a table")
            return
        }
        #expect(table.alignments == [.leading, .trailing, .leading, .center, .trailing, .leading, .leading, .trailing])
        #expect(table.toTSV().contains("A\t-12.5\t3\t4\t文本\t\t1\t2"))
    }

    @Test("Table rows follow content height even when the parent offers extra vertical space")
    func tableHeightFollowsContent() {
        func height(_ rows: [[String]], type: DynamicTypeSize = .large, offered: CGFloat = 2_000) -> CGFloat {
            let table = MarkdownTable(header: ["站点", "编号", "高度"], alignments: [.leading, .center, .trailing],
                                      rows: rows)
            let view = MarkdownTableView(table: table).environment(\.dynamicTypeSize, type)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 432, height: offered)).height
        }
        let rows = [["第499站", "测点12", "511"], ["**溪边**", "A"]]
        let normal = height(rows)
        #expect(normal > 0 && normal < 500)
        #expect(abs(height(rows, offered: 900) - normal) < 1)
        #expect(height(rows, type: .accessibility2) > normal)
        #expect(height(rows + [["下游", "B", "512"]]) > normal)
        let tall = String(repeating: "溪边", count: 36)
        let wrapped = [[tall, "测点12", "511"], rows[1]]
        #expect(height(wrapped) > normal)
        let tallLast = height([["A", "B", tall], rows[1]])
        #expect(abs(tallLast - height(wrapped)) < 1)
        #expect(abs(height([[tall, "B", tall], rows[1]]) - tallLast) < 1)
    }

    @Test("Long code scrolls horizontally and collapsed snippets retain their full preview height")
    func codePreviewHeight() {
        func height(_ count: Int, width: CGFloat = 432, type: DynamicTypeSize = .large) -> CGFloat {
            let value = String(repeating: "a", count: 80)
            let code = (1...count).map { "let line\($0) = \"\(value)\"" }
            let view = CodeBlockCard(language: "swift", code: code.joined(separator: "\n"))
                .environment(\.dynamicTypeSize, type)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 2_000)).height
        }
        let collapsed = height(36)
        #expect(collapsed > height(20))
        #expect(collapsed < height(30))
        #expect(abs(collapsed - height(31)) < 1)
        #expect(abs(collapsed - height(36, width: 321)) < 1)
        #expect(height(36, type: .accessibility2) > collapsed)
    }

    @Test("Code previews preserve Unicode, CRLF and trailing lines across the collapse threshold")
    func codePreviewBoundaries() {
        for n in [0, 1, 20, 30, 31, 36] {
            let lines = (0..<n).map { "let 行\($0) = \"🌱\"" }
            for separator in ["\n", "\r\n"] {
                let text = lines.joined(separator: separator)
                for code in [text, text + separator] {
                    let expected = code.components(separatedBy: "\n")
                    let preview = CodeBlockLines(code)
                    #expect(preview.count == expected.count)
                    #expect(preview.isLong == (expected.count > 30))
                    #expect(preview.collapsedCode == (expected.count > 30 ? expected.prefix(20).joined(separator: "\n") : code))
                    let card = CodeBlockCard(language: "swift", code: code)
                    #expect(card.copyButton.text() == code)
                }
            }
        }
    }

    @Test("History preparation stays near the reading anchor and skips live or oversized messages")
    func boundedHistoryPreparation() async {
        var messages = (0..<32).map { ChatMessage(role: .assistant, content: "$$x_{\($0)}$$") }
        messages[25].isStreaming = true
        messages[26].content = "~~~" + String(repeating: "站", count: 11_000)
        messages[27].content = "普通段落"
        messages[28] = ChatMessage(role: .user, content: "$$a$$")
        messages[29].content = "~~~swift\nlet n = 1\n~~~"
        let entries = messages[2...]
        let sources = MarkdownHistoryPreparation.sources(in: entries, through: messages[29].id)
        let expected = [29, 24, 23, 22].map { messages[$0].content }
        #expect(sources == expected)
        #expect(MarkdownHistoryPreparation.sources(in: entries, through: nil).first == messages[31].content)
        #expect(MarkdownHistoryPreparation.sources(in: entries, through: messages[2].id) == [messages[2].content])
        await MarkdownHistoryPreparation.prepare(sources, bodySize: 17, colorScheme: .dark)
        let cached = MathRenderer.cached(latex: "x_{24}", fontSize: 17 * 1.12, colorScheme: .dark, displayStyle: true)
        #expect((cached ?? nil) != nil)
    }

    @Test("MarkdownTableParser enforces column/cell limits, escaped pipes, and CSV injection protection")
    func tableParserBoundsAndTSVNeutralization() {
        let lines = [
            "| Formula | Value | Escaped |",
            "| :--- | ---: | :---: |",
            "| =SUM(A1:A2) | 42 | a\\|b |",
            "| -12.5 | @cmd | ok |"
        ]
        let parsed = MarkdownTableParser.parseTable(lines: lines, from: 0, remainingCells: 64)
        #expect(parsed != nil)
        guard case .table(let table) = parsed?.block else {
            Issue.record("Expected MarkdownBlock.table")
            return
        }
        #expect(table.alignments == [.leading, .trailing, .center])
        #expect(table.rows[0] == ["=SUM(A1:A2)", "42", "a|b"])

        let tsv = table.toTSV()
        #expect(tsv.contains("'=SUM(A1:A2)"))
        #expect(tsv.contains("'@cmd"))
        // Numeric negative values must NOT be prefixed with an apostrophe.
        #expect(tsv.contains("\n-12.5\t"))

        // Exceeding remaining cell budget degrades cleanly to bounded codeBlock fallback.
        let fallback = MarkdownTableParser.parseTable(lines: lines, from: 0, remainingCells: 2)
        guard case .codeBlock(let lang, let code) = fallback?.block else {
            Issue.record("Expected bounded codeBlock fallback when cell budget exceeded")
            return
        }
        #expect(lang.isEmpty)
        #expect(code.contains("Formula"))
        #expect(fallback?.cellCount == 0)
    }

    @Test("MarkdownMathBlockParser handles single-line, multi-line, and byte-bounded display math")
    func mathBlockParserDelimitersAndBounds() {
        let single = MarkdownMathBlockParser.parseMathBlock(lines: ["$$a^2 + b^2 = c^2$$"], from: 0)
        #expect(single?.tex == "a^2 + b^2 = c^2")
        #expect(single?.nextIndex == 1)

        let bracketed = MarkdownMathBlockParser.parseMathBlock(lines: ["\\[", "\\sum_{i=1}^n i", "\\]", "after"], from: 0)
        #expect(bracketed?.tex == "\\sum_{i=1}^n i")
        #expect(bracketed?.nextIndex == 3)

        let oversizedLines = ["$$"] + Array(repeating: String(repeating: "x", count: 200), count: 50) + ["$$"]
        #expect(MarkdownMathBlockParser.parseMathBlock(lines: oversizedLines, from: 0) == nil)
    }

    @Test("MarkdownStreamingPrefixCache matches longest prefix and preserves streaming equivalence")
    func streamingPrefixCacheAndIncrementalEquivalence() {
        let cache = MarkdownStreamingPrefixCache(maxEntries: 2)
        cache.store(MarkdownStreamingPrefixEntry(committedPrefix: "hello\n", committedBlocks: [.paragraph("hello")], remainingTableCells: 2048))
        cache.store(MarkdownStreamingPrefixEntry(committedPrefix: "hello\nworld\n", committedBlocks: [.paragraph("hello"), .paragraph("world")], remainingTableCells: 2048))
        let best = cache.matchLongestPrefix(for: "hello\nworld\nnext")
        #expect(best?.committedPrefix == "hello\nworld\n")
        #expect(best?.committedBlocks.count == 2)

        MarkdownBlockParser.resetStreamingCache()
        let document = """
        # Architecture Overview

        First paragraph with **bold** and `code` spanning enough characters to trigger incremental parsing past the 320-character threshold easily.

        | Layer | Responsibility |
        | --- | ---: |
        | Parsing | Block & table AST |
        | Math | Off-main-actor raster |

        $$E = mc^2$$

        > Quoted observation line 1
        > Quoted observation line 2

        ```swift
        let answer = 42 // comment
        ```
        """
        for step in stride(from: 40, through: document.count, by: 37) {
            let prefix = String(document.prefix(step))
            #expect(MarkdownBlockParser.parseStreaming(prefix) == MarkdownBlockParser.parse(prefix))
        }
        #expect(MarkdownBlockParser.parseStreaming(document) == MarkdownBlockParser.parse(document))
    }

    @Test("Literal streaming tails preserve delimiter splits, original bytes and subsequent tables")
    func streamingLiteralTails() {
        let marks = [String(repeating: "\u{60}", count: 3), "~~~"]
        let content = String(repeating: "e\u{301}👩🏽‍🔬中", count: 160)
        let table = "\n| 名称 | value |\n| - | - |\n| 中文 | 2 |\n"
        for newline in ["\n", "\r\n"] {
            for marker in marks {
                MarkdownBlockParser.resetStreamingCache()
                var source = marker + "swift" + newline + content
                let suffix = newline + "  " + marker + "suffix" + table
                for scalar in suffix.unicodeScalars {
                    source.unicodeScalars.append(scalar)
                    let actual = MarkdownBlockParser.parseStreaming(source)
                    let expected = MarkdownBlockParser.parse(source)
                    #expect(actual == expected)
                    if case let .codeBlock(_, a)? = actual.first,
                       case let .codeBlock(_, b)? = expected.first {
                        #expect(a.utf8.elementsEqual(b.utf8))
                    }
                }
            }
        }
        for (open, close) in [("$$", "$$"), ("\\[", "\\]")] {
            var math = content + "\n\n" + open + "pending\n# Heading\n~~~swift\nx\n~~~\n"
            for scalar in (close + "\n").unicodeScalars {
                _ = MarkdownBlockParser.parseStreaming(math)
                math.unicodeScalars.append(scalar)
                #expect(MarkdownBlockParser.parseStreaming(math) == MarkdownBlockParser.parse(math))
            }
        }
        for prefix in ["正文", "四. ", "Ⅻ) "] {
            for suffix in ["", "|", table, "\n# Heading", "\r\n  ---"] {
                let source = prefix + content + suffix
                #expect(MarkdownBlockParser.parseStreaming(source) == MarkdownBlockParser.parse(source))
            }
        }
    }

    @Test("Shared checkpoints cannot depend on lookahead belonging to another reply")
    func streamingBranchesWithDifferentLookahead() {
        let lead = String(repeating: "记录。", count: 120) + "\n\n"
        let branches = [
            ("# a|b\n", "ordinary\nplain", "-|-\nZ"),
            ("a|b\n-|-\nhi|lo\n", "ordinary\nplain", "row|second\nend"),
            ("$$x\n\n# Heading\n", String(repeating: "\nplain", count: 135), "$$\n")
        ]
        for (prefix, initialTail, newTail) in branches {
            MarkdownBlockParser.resetStreamingCache()
            _ = MarkdownBlockParser.parseStreaming(lead + prefix + initialTail)
            var branch = lead + prefix
            for scalar in newTail.unicodeScalars {
                branch.unicodeScalars.append(scalar)
                #expect(MarkdownBlockParser.parseStreaming(branch) == MarkdownBlockParser.parse(branch))
            }
        }
    }

    @Test("Streaming prefix admission and eviction obey the configured byte budget")
    func prefixCacheByteBudget() {
        func entry(_ text: String) -> MarkdownStreamingPrefixEntry {
            .init(committedPrefix: text, committedBlocks: [.paragraph(text)], remainingTableCells: 0)
        }
        let first = entry("first\n"), second = entry("later\n")
        let cache = MarkdownStreamingPrefixCache(maxEntries: 8, maxBytes: first.estimatedBytes)
        cache.store(first)
        cache.store(second)
        #expect(cache.matchLongestPrefix(for: first.committedPrefix) == nil)
        #expect(cache.matchLongestPrefix(for: second.committedPrefix) != nil)
        let oversized = entry(String(repeating: "界", count: 200))
        cache.store(oversized)
        #expect(cache.matchLongestPrefix(for: oversized.committedPrefix) == nil)
        #expect(cache.matchLongestPrefix(for: second.committedPrefix) != nil)
    }

    @Test("InlineMathParser preserves currency, escaped dollars, and code spans while isolating formulas")
    func inlineMathParserEdgeCases() {
        let priceSegments = InlineMathParser.split("Cost is $5 and $10 today")
        #expect(priceSegments == [.text("Cost is $5 and $10 today")])

        let codeSpanSegments = InlineMathParser.split("Run `$HOME/bin` then solve $x+1=2$ ok")
        #expect(codeSpanSegments == [
            .text("Run `$HOME/bin` then solve "),
            .math("x+1=2", display: false),
            .text(" ok")
        ])

        let escapedSegments = InlineMathParser.split(#"Pay \$50 or \(\beta\)"#)
        #expect(escapedSegments == [
            .text(#"Pay \$50 or "#),
            .math(#"\beta"#, display: false)
        ])
    }

    @Test("SyntaxHighlighter and InlineMarkdownCache respect plain-text fast paths and caching")
    func syntaxHighlighterAndInlineCacheContracts() {
        SyntaxHighlighter.clearCache()
        InlineMarkdownCache.clear()

        let plain = SyntaxHighlighter.highlight(code: "let x = 1", language: "txt", cacheable: true)
        #expect(plain == AttributedString("let x = 1"))

        let swiftHighlighted = SyntaxHighlighter.highlight(code: "let x = 42 // note", language: "swift", cacheable: true)
        #expect(String(swiftHighlighted.characters) == "let x = 42 // note")
        #expect(swiftHighlighted != AttributedString("let x = 42 // note"))

        let jsonHighlighted = SyntaxHighlighter.highlight(code: #"{"ok": true, "url": "https://a.b//c"}"#, language: "json", cacheable: true)
        #expect(String(jsonHighlighted.characters) == #"{"ok": true, "url": "https://a.b//c"}"#)

        let inlineA = InlineMarkdownCache.attributedString(for: "**bold** and *italic*", cacheable: true)
        let inlineB = InlineMarkdownCache.attributedString(for: "**bold** and *italic*", cacheable: true)
        #expect(inlineA != nil)
        #expect(inlineA == inlineB)
    }

    @Test("MathRenderer async path populates cache and rejects empty or malformed LaTeX")
    func mathRendererAsyncAndCacheLookup() async {
        let rendered = await MathRenderer.renderAsync(
            latex: "x^2 + y^2 = r^2",
            fontSize: 17,
            colorScheme: .light,
            displayStyle: false
        )
        #expect(rendered != nil)
        let cached = MathRenderer.cached(
            latex: "x^2 + y^2 = r^2",
            fontSize: 17,
            colorScheme: .light,
            displayStyle: false
        )
        #expect(cached != nil)
        #expect((cached ?? nil) != nil)

        let invalid = await MathRenderer.renderAsync(
            latex: "\\frac{1}{",
            fontSize: 17,
            colorScheme: .light,
            displayStyle: true
        )
        #expect(invalid == nil)
    }
}
