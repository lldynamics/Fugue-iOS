import CryptoKit
import Foundation

/// Compile with the production sources and -O. The digest lets two revisions compare outputs.
@main
enum CorePathBenchmark {
    static func main() {
        if CommandLine.arguments.contains("--check-unicode") {
            checkUnicodeChunks()
            return
        }
        let unit = "读书时做笔记。Next paragraph, details! 👩🏽‍💻 e\u{301}\r\n"
        for repetitions in [10, 500, 5_000, 50_000] {
            let text = String(repeating: unit, count: repetitions)
            measure("TTS characters=\(text.count)") {
                CloudSpeechTextChunker.splitForStreaming(text)
            }
        }

        let payloads = (0..<10_000).map { Data("Attachment \($0)".utf8) }
        measure("CAS short SHA-256 x\(payloads.count)") {
            payloads.map(CASBlobStore.sha256Hex(of:))
        }
    }

    private static func checkUnicodeChunks() {
        var seed: UInt64 = 0xc0ffee
        func pick(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(upper))
        }
        let tokens = ["中", "g", "👩🏽‍💻", "🇨🇳", "e\u{301}", " ", "。", "!", ",", "\n", "\r\n",
                      "：", "क्", "🫠", "1️⃣", "。\u{301}", "\u{00a0}", "\t", " \u{301}", "Z"]
        let limits = [Int.min, 0, 1, 120, 121, 400, 520, 3200, Int.max]
        let whitespace = CharacterSet.whitespacesAndNewlines
        var checksum = SHA256()
        for index in 0..<700 {
            let size = pick(index.isMultiple(of: 20) ? 6200 : 1500)
            let input = (0..<size).map { _ in tokens[pick(tokens.count)] }.joined()
            let first = limits[pick(limits.count)]
            let next = limits[pick(limits.count)]
            let chunks = CloudSpeechTextChunker.splitForStreaming(input, firstChunkMax: first, subsequentMax: next)
            let expected = input.unicodeScalars.filter { !whitespace.contains($0) }
            let actual = chunks.joined().unicodeScalars.filter { !whitespace.contains($0) }
            precondition(actual.elementsEqual(expected), "Input content changed in case \(index)")
            for (offset, chunk) in chunks.enumerated() {
                let bound = min(4096, offset == 0 ? max(120, first) : max(400, next))
                precondition(!chunk.isEmpty && chunk.count <= bound, "Invalid chunk length in case \(index)")
                checksum.update(data: Data(chunk.utf8))
                checksum.update(data: Data([0]))
            }
            checksum.update(data: Data([0xff]))
        }
        print("Unicode cases=700 \(checksum.finalize())")
    }

    private static func measure(_ label: String, run: () -> [String]) {
        var times: [Double] = []
        var output = [String]()
        for trial in 0..<6 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = run()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if trial > 0 { times.append(ms) }
            output = result
        }
        let digest = SHA256.hash(data: Data(output.joined(separator: "\u{0}").utf8))
        print("\(label) median_ms=\(String(format: "%.4f", times.sorted()[2])) outputs=\(output.count) \(digest)")
    }
}
