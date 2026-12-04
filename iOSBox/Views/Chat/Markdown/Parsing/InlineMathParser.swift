import Foundation

/// Pure inline LaTeX delimiter splitter separating prose text from `$...$`, `$$...$$`, and `\(...\)` segments.
enum InlineMathParser {
    static let maximumInputCharacters = 2_000

    /// Splits a paragraph into text and math segments.
    /// Recognizes `\( … \)`, `$$ … $$` and `$ … $`. For single `$`, the opening `$` must be
    /// followed by a non-space and the closing `$` preceded by a non-space and not followed by a
    /// digit, so prices like "$5 and $10" stay plain text. `\$` and code spans are left alone.
    static func split(_ text: String) -> [InlineMathSegment] {
        guard text.contains("$") || text.contains("\\(") else { return [.text(text)] }

        let chars = Array(text)
        var segments: [InlineMathSegment] = []
        var buffer = ""
        var i = 0

        func flush() {
            if !buffer.isEmpty {
                segments.append(.text(buffer))
                buffer = ""
            }
        }

        while i < chars.count {
            let c = chars[i]

            // Code span: copy verbatim up to the closing backtick.
            if c == "`" {
                if let close = chars[(i + 1)...].firstIndex(of: "`") {
                    buffer.append(contentsOf: chars[i...close])
                    i = close + 1
                    continue
                }
            }

            if c == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "$" {
                    buffer.append(contentsOf: "\\$")
                    i += 2
                    continue
                }
                if next == "(", let close = find(["\\", ")"], in: chars, from: i + 2) {
                    let tex = String(chars[(i + 2)..<close])
                    if !tex.trimmingCharacters(in: .whitespaces).isEmpty {
                        flush()
                        segments.append(.math(tex, display: false))
                        i = close + 2
                        continue
                    }
                }
            }

            if c == "$" {
                if i + 1 < chars.count, chars[i + 1] == "$",
                   let close = find(["$", "$"], in: chars, from: i + 2) {
                    let tex = String(chars[(i + 2)..<close])
                    if !tex.trimmingCharacters(in: .whitespaces).isEmpty {
                        flush()
                        segments.append(.math(tex, display: true))
                        i = close + 2
                        continue
                    }
                }
                if let close = closingDollar(in: chars, openingAt: i) {
                    flush()
                    segments.append(.math(String(chars[(i + 1)..<close]), display: false))
                    i = close + 1
                    continue
                }
            }

            buffer.append(c)
            i += 1
        }
        flush()
        return segments
    }

    private static func find(_ pattern: [Character], in chars: [Character], from start: Int) -> Int? {
        guard !pattern.isEmpty, start <= chars.count - pattern.count else { return nil }
        let limit = min(chars.count - pattern.count, start + maximumInputCharacters)
        var j = start
        outer: while j <= limit {
            for k in 0..<pattern.count where chars[j + k] != pattern[k] {
                j += 1
                continue outer
            }
            return j
        }
        return nil
    }

    private static func closingDollar(in chars: [Character], openingAt open: Int) -> Int? {
        let first = open + 1
        guard first < chars.count, !chars[first].isWhitespace, chars[first] != "$" else { return nil }
        var j = first
        while j < chars.count && j <= first + maximumInputCharacters {
            let c = chars[j]
            if c == "\n" { return nil } // inline math doesn't span lines
            if c == "\\" { j += 2; continue }
            if c == "$" {
                let precededBySpace = chars[j - 1].isWhitespace
                let followedByDigit = j + 1 < chars.count && chars[j + 1].isNumber
                if !precededBySpace && !followedByDigit && j > first {
                    return j
                }
                if precededBySpace { return nil }
            }
            j += 1
        }
        return nil
    }
}
