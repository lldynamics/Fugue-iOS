import Foundation
import FugueCore

/// Redacts sensitive values and bounds tool call payloads before persisting in `AssistanceMetadata`.
enum ToolCallPayloadSanitizer {
    static let maxPersistedArgumentsBytes = 4_096
    static let maxPersistedOutputBytes = 8_192
    static let maxErrorDetailBytes = 1_024

    private static let sensitiveExactKeys: Set<String> = [
        "password", "passwd", "pwd", "secret", "token", "apikey", "api_key",
        "authorization", "auth", "cookie", "set-cookie", "set_cookie",
        "credential", "credentials", "privatekey", "private_key",
        "accesskey", "access_key", "refreshkey", "refresh_key",
        "sessionkey", "session_key", "bearer", "client_secret", "clientsecret"
    ]

    private static let sensitiveKeyTokens: Set<String> = [
        "password", "passwd", "pwd", "secret", "token", "apikey",
        "authorization", "cookie", "credential", "credentials",
        "privatekey", "accesskey", "refreshkey", "sessionkey", "bearer"
    ]

    static func sanitizeArguments(_ raw: String) -> (text: String, truncated: Bool) {
        sanitizePayload(raw, maxBytes: maxPersistedArgumentsBytes)
    }

    static func sanitizeOutput(_ raw: String) -> (text: String, truncated: Bool) {
        sanitizePayload(raw, maxBytes: maxPersistedOutputBytes)
    }

    static func sanitizeError(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return sanitizePayload(trimmed, maxBytes: maxErrorDetailBytes).text
    }

    static func sanitizePayload(_ raw: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }

        let processed: String
        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           (parsed is [String: Any] || parsed is [Any]) {
            let redactedObj = redactJSON(parsed)
            if JSONSerialization.isValidJSONObject(redactedObj),
               let encoded = try? JSONSerialization.data(
                   withJSONObject: redactedObj,
                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
               ) {
                processed = String(decoding: encoded, as: UTF8.self)
            } else {
                processed = redactPlainText(trimmed)
            }
        } else if trimmed.hasPrefix("{") || trimmed.hasPrefix("[\"") || trimmed.hasPrefix("[{") {
            // Older summaries can stop inside a quoted credential. Never persist the unparsed fragment.
            return ("[REDACTED]", true)
        } else {
            processed = redactPlainText(trimmed)
        }

        return truncateUTF8(processed, maxBytes: maxBytes)
    }

    static func isSensitiveKey(_ key: String) -> Bool {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if sensitiveExactKeys.contains(lower) { return true }
        let compact = lower.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        if sensitiveExactKeys.contains(compact) || compact.hasSuffix("apikey") { return true }
        let parts = lower.split { ch in
            ch == "_" || ch == "-" || ch == "." || ch == " "
        }.map(String.init)
        for part in parts {
            if sensitiveKeyTokens.contains(part) { return true }
        }
        // Handle camelCase boundaries such as accessToken / apiKey / clientSecret.
        let camelParts = splitCamelCase(key).map { $0.lowercased() }
        for part in camelParts where sensitiveKeyTokens.contains(part) {
            return true
        }
        return false
    }

    private static func splitCamelCase(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in input {
            if ch == "_" || ch == "-" || ch == "." || ch == " " {
                if !current.isEmpty { tokens.append(current); current = "" }
                continue
            }
            if ch.isUppercase && !current.isEmpty, let last = current.last, last.isLowercase {
                tokens.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func redactJSON(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                if isSensitiveKey(k) {
                    out[k] = "[REDACTED]"
                } else {
                    out[k] = redactJSON(v)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map { redactJSON($0) }
        }
        if let string = value as? String {
            return redactPlainText(string)
        }
        return value
    }

    private static func redactPlainText(_ text: String) -> String {
        var out = EndpointRedactor.redactSecrets(in: text)
        out = out.replacing(#/(?im)^([ \t]*(?:authorization|cookie|set-cookie|x-api-key|api-key)[ \t]*:[ \t]*)[^\r\n]+/#) { match in
            "\(match.1)[REDACTED]"
        }
        return out
    }

    /// Truncates strictly within `maxBytes` UTF-8 bytes on `Character` boundaries so CJK and emoji are never split.
    static func truncateUTF8(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard maxBytes > 0 else { return ("", !text.isEmpty) }
        if text.utf8.count <= maxBytes {
            return (text, false)
        }
        var used = 0
        var end = text.startIndex
        for idx in text.indices {
            let char = text[idx]
            let charBytes = char.utf8.count
            if used + charBytes > maxBytes {
                break
            }
            used += charBytes
            end = text.index(after: idx)
        }
        return (String(text[..<end]), true)
    }
}

extension ToolCallRecord {
    var displayTitle: String {
        switch effectiveKind {
        case .webSearch:
            return String(localized: "网页搜索")
        case .searchDocuments:
            return String(localized: "文档检索")
        case .proposeMemory:
            return String(localized: "记忆建议")
        case .mcp:
            if let serverName, !serverName.isEmpty {
                let prefix = "\(serverName) · "
                if name.hasPrefix(prefix) {
                    let stripped = String(name.dropFirst(prefix.count))
                    if !stripped.isEmpty { return stripped }
                }
            }
            return name.isEmpty ? (rawToolName ?? String(localized: "MCP 工具")) : name
        case .other:
            return name.isEmpty ? (rawToolName ?? String(localized: "工具")) : name
        }
    }

    var kindTitle: String {
        switch effectiveKind {
        case .webSearch: return String(localized: "联网搜索")
        case .searchDocuments: return String(localized: "本地文档")
        case .proposeMemory: return String(localized: "个人记忆")
        case .mcp: return String(localized: "MCP 工具")
        case .other: return String(localized: "内置工具")
        }
    }

    var statusTitle: String {
        switch effectiveStatus {
        case .queued: return String(localized: "排队中")
        case .awaitingApproval: return String(localized: "等待确认")
        case .running: return String(localized: "执行中")
        case .succeeded: return String(localized: "已完成")
        case .failed: return String(localized: "失败")
        case .denied: return String(localized: "已拒绝")
        case .cancelled: return String(localized: "已跳过")
        }
    }

    func sanitizedForPersistence(coerceActiveToCancelled: Bool = false) -> ToolCallRecord {
        var copy = self
        if let ms = copy.durationMs {
            copy.durationMs = max(0, ms)
        }
        if let round = copy.round {
            copy.round = max(1, round)
        }
        if !copy.argumentsSummary.isEmpty {
            copy.argumentsSummary = ToolCallPayloadSanitizer.sanitizePayload(copy.argumentsSummary, maxBytes: ToolCallPayloadSanitizer.maxErrorDetailBytes).text
        }
        if !copy.resultSummary.isEmpty {
            copy.resultSummary = ToolCallPayloadSanitizer.sanitizePayload(copy.resultSummary, maxBytes: ToolCallPayloadSanitizer.maxErrorDetailBytes).text
        }
        if let args = copy.argumentsPreview {
            let clean = ToolCallPayloadSanitizer.sanitizeArguments(args)
            copy.argumentsPreview = clean.text.isEmpty ? nil : clean.text
            copy.argumentsTruncated = (copy.argumentsTruncated == true) || clean.truncated
        }
        if let output = copy.outputPreview {
            let clean = ToolCallPayloadSanitizer.sanitizeOutput(output)
            copy.outputPreview = clean.text.isEmpty ? nil : clean.text
            copy.outputTruncated = (copy.outputTruncated == true) || clean.truncated
        }
        copy.errorDetail = ToolCallPayloadSanitizer.sanitizeError(copy.errorDetail)

        if coerceActiveToCancelled, copy.effectiveStatus.isActive {
            copy.status = .cancelled
            copy.succeeded = false
            if copy.resultSummary.isEmpty {
                copy.resultSummary = String(localized: "已跳过")
            }
        }
        return copy
    }

    static func formattedDuration(_ ms: Int) -> String {
        let safe = max(0, ms)
        if safe < 1_000 {
            return "\(safe) ms"
        }
        return RequestLedger.seconds(safe)
    }
}
