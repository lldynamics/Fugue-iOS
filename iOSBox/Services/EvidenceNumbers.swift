import Foundation

enum EvidenceNumbers {
    static func tokens(_ text: String) -> [String] {
        text.matches(of: /[+-]?\d+(?:[.,]\d+)*(?:\s?(?:万元|元|吨|毫米|厘米|平方米|米|天|月|日|年|%|％|kg|km|mm|cm|m²|m³|m|USD|CNY))?/).map {
            String($0.output).replacingOccurrences(of: " ", with: "")
        }
    }

    static func unmatched(in text: String, source: String) -> [String] {
        let evidence = Set(tokens(source))
        return tokens(text).filter { !evidence.contains($0) }
    }
}
