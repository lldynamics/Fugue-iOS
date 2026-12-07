import Foundation

// xcrun swiftc -O iOSBox/Views/Chat/Markdown/Models/MarkdownBlockModels.swift iOSBox/Views/Chat/Markdown/Parsing/*.swift scripts/benchmark_streaming_markdown.swift -o /tmp/iosbox-markdown-bench
@main
enum StreamingMarkdownBenchmark {
    static func main() {
        for length in [8_000, 32_000] {
            measure(length: length, openCode: false)
            measure(length: length, openCode: true)
        }
    }

    private static func measure(length: Int, openCode: Bool) {
        let unit = openCode ? "    let reading = sample.next() // 附注\n" : "这是一段合成的笔记正文，用于比较长回复在持续追加内容时的解析开销。\n\n"
        let body = String(repeating: unit, count: length / unit.count + 1).prefix(length)
        let initial = (openCode ? "~~~swift\n" : "") + body
        let paragraphBreak = openCode ? "\n    " : "\n\n"
        var samples: [Double] = []
        for _ in 0..<5 {
            MarkdownBlockParser.resetStreamingCache()
            var source = initial
            var blocks = MarkdownBlockParser.parseStreaming(source)
            for index in 0..<35 {
                source += index.isMultiple(of: 4) ? paragraphBreak : "新增片段"
                let start = DispatchTime.now().uptimeNanoseconds
                blocks = MarkdownBlockParser.parseStreaming(source)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if index >= 5 { samples.append(Double(elapsed) / 1_000_000) }
            }
            precondition(blocks == MarkdownBlockParser.parse(source))
        }
        samples.sort()
        let middle = samples.count / 2
        let median = (samples[middle - 1] + samples[middle]) / 2
        let p95 = samples[Int(ceil(Double(samples.count) * 0.95)) - 1]
        let label = openCode ? "open-code" : "paragraphs"
        print("\(label) body_characters=\(length) median_ms=\(String(format: "%.5f", median)) p95_ms=\(String(format: "%.5f", p95))")
    }
}
