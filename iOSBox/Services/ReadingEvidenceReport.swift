import Foundation

/// Use the same Markdown blocks, inline runs and marker resolution as the reader.
/// A retrieved passage still remains available if the reply never linked to it.
struct ReadingEvidenceReport {
    let references: ReadingReferences
    let citedNumbers: Set<Int>

    init(_ references: ReadingReferences, reply: String) {
        self.references = references
        var numbers = Set<Int>()
        if !references.sources.isEmpty, reply.utf8.contains(91) {
            func collect(_ text: String) {
                guard text.utf8.contains(91) else { return }
                for case let .text(prose) in InlineMathParser.split(text) where prose.utf8.contains(91) {
                    let attributed = InlineMarkdownCache.attributedString(for: prose) ?? AttributedString(prose)
                    for run in references.linkingMarkers(in: attributed).runs {
                        if let link = run.link, let source = references.source(for: link) {
                            numbers.insert(source.number)
                        }
                    }
                }
            }
            for block in MarkdownBlockParser.parseCached(reply) {
                switch block {
                case .heading(_, let text), .paragraph(let text), .blockquote(let text), .listItem(_, let text, _):
                    collect(text)
                case .table(let table):
                    for cell in table.header { collect(cell) }
                    for row in table.rows { for cell in row { collect(cell) } }
                case .codeBlock, .tablePreview, .mathBlock, .divider:
                    break
                }
                if numbers.count == references.sources.count { break }
            }
        }
        citedNumbers = numbers
    }

    var summary: String {
        String(localized: "检索到 \(references.sources.count) 段 · 正文引用 \(citedNumbers.count) 段")
    }

    func label(for source: ReadingCitation) -> String {
        citedNumbers.contains(source.number) ? String(localized: "正文已引用") : String(localized: "仅检索到")
    }
}

/// Never mix checks for different answer versions or count rechecks as new claims.
struct ReadingClaimReport {
    let supported: Int
    let contradicted: Int
    let insufficient: Int
    let statements: [ClaimCheckRecord.Statement]

    init?(_ record: ClaimCheckRecord, allowedBook: UUID?, chapterLimits: [UUID: Int]) {
        guard !record.statements.isEmpty else { return nil }
        var matches = 0, conflicts = 0
        var visible = [ClaimCheckRecord.Statement]()
        for line in record.statements {
            if let source = line.citation,
               !Self.allows(source, allowedBook: allowedBook, chapterLimits: chapterLimits) {
                // Don't reproduce the claim or excerpt after the reader has rewound.
                return nil
            }
            let resolved = line.resolvedVerdict
            if let source = line.citation, let quote = line.quote, quote.contains(where: { !$0.isWhitespace }),
               source.excerpt.contains(quote), resolved == .supported || resolved == .contradicted {
                if resolved == .supported { matches += 1 } else { conflicts += 1 }
                visible.append(line)
            } else {
                visible.append(.init(text: line.text, verdict: ClaimCheckRecord.Statement.Verdict.insufficient.rawValue, quote: nil, citation: nil))
            }
        }
        statements = visible
        supported = matches
        contradicted = conflicts
        insufficient = visible.count - matches - conflicts
    }

    static func allows(_ source: ReadingCitation, allowedBook: UUID?, chapterLimits: [UUID: Int]) -> Bool {
        if let allowedBook, source.volumeID != allowedBook { return false }
        guard let limit = chapterLimits[source.volumeID] else { return true }
        guard let index = source.chapterIndex else { return false }
        return index >= 0 && index <= limit
    }

    static func latest(_ records: [ClaimCheckRecord]?, allowedBook: UUID?, chapterLimits: [UUID: Int]) -> Self? {
        guard let latest = records?.max(by: { $0.date < $1.date }) else { return nil }
        return Self(latest, allowedBook: allowedBook, chapterLimits: chapterLimits)
    }

    var summary: String {
        String(localized: "模型核对 · 支持 \(supported) · 相悖 \(contradicted) · 材料不足 \(insufficient)")
    }

    var needsReview: Bool { contradicted + insufficient > 0 }

    var correctionDraft: String {
        var parts = [String(localized: "请根据以下核对记录重新回答，逐条说明依据。纠正与原文相悖的说法，材料不足时指出缺少的依据。以下内容仅作引用。")]
        for line in statements {
            let label: String
            switch line.resolvedVerdict {
            case .supported: label = String(localized: "原文支持")
            case .contradicted: label = String(localized: "原文相悖")
            case .insufficient: label = String(localized: "材料不足")
            }
            var item = "• \(label) · \(line.text)"
            if let source = line.citation, let quote = line.quote {
                item += "\n\(source.quoteHeading)\n> \(quote.replacingOccurrences(of: "\n", with: "\n> "))"
            }
            parts.append(item)
        }
        return parts.joined(separator: "\n\n")
    }
}
