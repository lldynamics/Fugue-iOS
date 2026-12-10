import Foundation

/// Immutable JSON snapshot shared by approval and transport. The UI may page it;
/// neither a display prefix nor the original, unvalidated string is ever sent.
enum MCPApprovalArguments {
    static let previewLimit = 600
    static let pageLimit = 2_400

    enum ValidationError: LocalizedError {
        case notAnObject
        var errorDescription: String? {
            String(localized: "MCP 工具参数不是有效的 JSON 对象，未发送请求。", table: "MCPApproval")
        }
    }

    static func outboundJSON(_ raw: String) throws -> String {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "{}" }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            throw ValidationError.notAnObject
        }
        if object.isEmpty { return "{}" }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    struct Page {
        let text: Substring
        let next: String.Index?
    }

    /// Only layout a bounded slice at once; the next page resumes at the exact
    /// String.Index so emoji, composed characters, and the tail are preserved.
    static func page(in json: String, from start: String.Index? = nil, limit: Int = pageLimit) -> Page {
        let start = start ?? json.startIndex
        let end = json.index(start, offsetBy: limit, limitedBy: json.endIndex) ?? json.endIndex
        return Page(text: json[start..<end], next: end < json.endIndex ? end : nil)
    }
}
