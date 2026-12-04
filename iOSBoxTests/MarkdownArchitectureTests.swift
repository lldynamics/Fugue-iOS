import Foundation
import SwiftUI
import Testing
@testable import iOSBox

@Suite("Markdown Rendering Architecture Tests", .serialized)
@MainActor
struct MarkdownArchitectureTests {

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
