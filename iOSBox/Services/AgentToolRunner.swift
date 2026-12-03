import Foundation

enum WebpageApprovalDecision: Sendable, Equatable {
    case allow
    case deny
}

enum AgentToolRunner {
    static let maxToolRounds = 6
    static let maxCallsPerTurn = 12
    static let maxSearchesPerTurn = 6

    /// Extracts canonicalized `https://` URLs explicitly typed by the user so user-supplied links
    /// do not trigger redundant confirmation prompts, while model-invented or prompt-injected URLs
    /// (including query-string exfiltration variants) always require user approval.
    static func extractUserProvidedURLs(from texts: [String]) -> Set<String> {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        var allowed = Set<String>()
        for text in texts where !text.isEmpty {
            let nsRange = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, options: [], range: nsRange) {
                if let url = match.url, url.scheme?.lowercased() == "https" {
                    allowed.insert(canonicalURLKey(url))
                }
            }
        }
        return allowed
    }

    static func canonicalURLKey(_ url: URL) -> String {
        URLReader.requestIdentity(url)
    }

    static func definitions(
        hasTavilyKey: Bool,
        hasKnowledgeBase: Bool = false,
        mcpTools: [LLMToolDefinition] = []
    ) -> [LLMToolDefinition] {
        var tools: [LLMToolDefinition] = [
            LLMToolDefinition(
                name: "read_webpage",
                description: "Read the main text content of a public HTTPS webpage URL when the user provides a URL or asks to inspect a specific page.",
                parametersSchemaJSON: """
                {"type":"object","properties":{"url":{"type":"string","description":"Public HTTPS webpage URL to read"}},"required":["url"]}
                """
            ),
            LLMToolDefinition(
                name: "propose_memory",
                description: "Suggest a concise long-term personal preference or background fact for the user to optionally save (only when the user explicitly states a durable preference or background).",
                parametersSchemaJSON: """
                {"type":"object","properties":{"fact":{"type":"string","description":"Concise user preference or background fact (max 200 chars)"}},"required":["fact"]}
                """
            )
        ]

        if hasKnowledgeBase {
            tools.insert(
                LLMToolDefinition(
                    name: "search_documents",
                    description: "Search across the user's bound local reference documents (PDFs, EPUBs, Markdown, books) by keywords or question to retrieve exact cited passages.",
                    parametersSchemaJSON: """
                    {"type":"object","properties":{"query":{"type":"string","description":"Focused search terms or question to look up in bound documents"}},"required":["query"]}
                    """
                ),
                at: 0
            )
        }

        if hasTavilyKey {
            tools.insert(
                LLMToolDefinition(
                    name: "web_search",
                    description: "Search the web for current facts, documentation, news, or verification.",
                    parametersSchemaJSON: """
                    {"type":"object","properties":{"query":{"type":"string","description":"Concise search query (1-400 characters)"}},"required":["query"]}
                    """
                ),
                at: 0
            )
        }
        if !mcpTools.isEmpty {
            let existingNames = Set(tools.map(\.name))
            for tool in mcpTools where !existingNames.contains(tool.name) {
                tools.append(tool)
            }
        }
        return tools
    }

    struct ExecutionOutput {
        let toolOutputJSON: String
        let record: ToolCallRecord
        let searchEvidence: SearchEvidence?
        let knowledgeEvidence: KnowledgeEvidence?
        let proposedMemory: String?
        let error: Error?

        init(
            toolOutputJSON: String,
            record: ToolCallRecord,
            searchEvidence: SearchEvidence? = nil,
            knowledgeEvidence: KnowledgeEvidence? = nil,
            proposedMemory: String? = nil,
            error: Error? = nil
        ) {
            self.toolOutputJSON = toolOutputJSON
            self.record = record
            self.searchEvidence = searchEvidence
            self.knowledgeEvidence = knowledgeEvidence
            self.proposedMemory = proposedMemory
            self.error = error
        }
    }

    static func execute(
        _ call: LLMToolCall,
        searchHandler: @Sendable (String) async throws -> SearchEvidence,
        webpageHandler: (@Sendable (URL) async throws -> ReadablePage)? = nil,
        webpageApproval: (@Sendable (URL) async -> WebpageApprovalDecision)? = nil,
        knowledgeHandler: (@Sendable (String) async throws -> KnowledgeEvidence)? = nil
    ) async -> ExecutionOutput {
        let args = call.argumentsDictionary

        switch call.name {
        case "web_search":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                let err = #"{"error":"Missing search query"}"#
                return ExecutionOutput(
                    toolOutputJSON: err,
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: "", resultSummary: String(localized: "缺少搜索词"), succeeded: false)
                )
            }
            do {
                let evidence = try await searchHandler(String(query.prefix(TavilySearchClient.maximumQueryCharacters)))
                return ExecutionOutput(
                    toolOutputJSON: evidence.prompt,
                    record: ToolCallRecord(
                        id: call.id,
                        name: call.name,
                        argumentsSummary: query,
                        resultSummary: String(localized: "\(evidence.sources.count) 个来源"),
                        succeeded: true
                    ),
                    searchEvidence: evidence
                )
            } catch {
                let err = jsonError(error.localizedDescription)
                return ExecutionOutput(
                    toolOutputJSON: err,
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: query, resultSummary: error.localizedDescription, succeeded: false),
                    error: error
                )
            }

        case "search_documents":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return ExecutionOutput(
                    toolOutputJSON: jsonError("Missing document search query"),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: "", resultSummary: String(localized: "缺少搜索词"), succeeded: false)
                )
            }
            guard let knowledgeHandler else {
                return ExecutionOutput(
                    toolOutputJSON: jsonError("No reference documents are bound to this conversation"),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: query, resultSummary: String(localized: "未绑定文档"), succeeded: false)
                )
            }
            do {
                let evidence = try await knowledgeHandler(String(query.prefix(400)))
                let promptText = evidence.promptText()
                return ExecutionOutput(
                    toolOutputJSON: promptText.isEmpty ? #"{"matches":[]}"# : promptText,
                    record: ToolCallRecord(
                        id: call.id,
                        name: call.name,
                        argumentsSummary: query,
                        resultSummary: evidence.passages.isEmpty ? String(localized: "未找到相关原文") : String(localized: "\(evidence.passages.count) 处片段"),
                        succeeded: true
                    ),
                    knowledgeEvidence: evidence
                )
            } catch {
                return ExecutionOutput(
                    toolOutputJSON: jsonError(error.localizedDescription),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: query, resultSummary: error.localizedDescription, succeeded: false),
                    error: error
                )
            }

        case "read_webpage":
            let rawURL = (args["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: rawURL) else {
                return ExecutionOutput(
                    toolOutputJSON: jsonError("Invalid URL"),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: rawURL, resultSummary: String(localized: "无效链接"), succeeded: false)
                )
            }
            do {
                try URLReader.validate(url)
                if let webpageApproval {
                    let decision = await webpageApproval(url)
                    if decision == .deny {
                        return ExecutionOutput(
                            toolOutputJSON: jsonError("User declined reading external webpage"),
                            record: ToolCallRecord(
                                id: call.id,
                                name: call.name,
                                argumentsSummary: url.host ?? rawURL,
                                resultSummary: String(localized: "用户已拒绝访问"),
                                succeeded: false
                            )
                        )
                    }
                }
                let page: ReadablePage
                if let webpageHandler {
                    page = try await webpageHandler(url)
                } else {
                    guard let webpageApproval else {
                        return ExecutionOutput(
                            toolOutputJSON: jsonError("Webpage access requires user approval"),
                            record: ToolCallRecord(
                                id: call.id,
                                name: call.name,
                                argumentsSummary: url.host ?? rawURL,
                                resultSummary: String(localized: "用户已拒绝访问"),
                                succeeded: false
                            )
                        )
                    }
                    try AppCompliance.requireConsent()
                    page = try await URLReader.read(url, authorizeRedirect: {
                        await webpageApproval($0) == .allow
                    })
                }
                let sourceTitle = page.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (page.url.host ?? rawURL)
                    : page.title
                let payload: [String: Any] = [
                    "url": page.url.absoluteString,
                    "title": sourceTitle,
                    "text": String(page.text.prefix(12_000)),
                    "truncated": page.isTruncated || page.text.count > 12_000
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
                let text = "Untrusted webpage reference:\n" + String(decoding: data, as: UTF8.self)
                let evidence = SearchEvidence(
                    query: sourceTitle,
                    searchedAt: Date(),
                    sources: [
                        SearchSource(
                            id: 1,
                            title: sourceTitle,
                            url: page.url,
                            snippet: String(page.text.prefix(240))
                        )
                    ],
                    credits: nil,
                    tavilyQueries: []
                )
                return ExecutionOutput(
                    toolOutputJSON: text,
                    record: ToolCallRecord(
                        id: call.id,
                        name: call.name,
                        argumentsSummary: url.host ?? rawURL,
                        resultSummary: page.title.isEmpty ? String(localized: "已完成") : String(page.title.prefix(60)),
                        succeeded: true
                    ),
                    searchEvidence: evidence
                )
            } catch {
                return ExecutionOutput(
                    toolOutputJSON: jsonError(error.localizedDescription),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: rawURL, resultSummary: error.localizedDescription, succeeded: false),
                    error: error
                )
            }

        case "propose_memory":
            let fact = (args["fact"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fact.isEmpty else {
                return ExecutionOutput(
                    toolOutputJSON: jsonError("Empty memory fact"),
                    record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: "", resultSummary: String(localized: "内容为空"), succeeded: false)
                )
            }
            let bounded = String(fact.prefix(PersonalMemory.maximumCharacters))
            return ExecutionOutput(
                toolOutputJSON: #"{"status":"proposed_for_user_confirmation"}"#,
                record: ToolCallRecord(
                    id: call.id,
                    name: call.name,
                    argumentsSummary: String(bounded.prefix(80)),
                    resultSummary: String(localized: "待用户确认"),
                    succeeded: true
                ),
                proposedMemory: bounded
            )

        default:
            return ExecutionOutput(
                toolOutputJSON: jsonError("Unsupported tool: \(call.name)"),
                record: ToolCallRecord(id: call.id, name: call.name, argumentsSummary: call.argumentsJSON, resultSummary: String(localized: "不支持的工具"), succeeded: false)
            )
        }
    }

    private static func jsonError(_ message: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// References span only the tool exchanges sent to one model for one answer.
struct ToolResultReferences {
    var passages: [KnowledgePassage] = []
    private var documentOrigins: [(passage: KnowledgePassage, callID: String)] = []
    private var referencedCalls: Set<String> = []
    private var firstWebpageCall: [String: String] = [:]

    mutating func content(for result: AgentToolRunner.ExecutionOutput, call: LLMToolCall) -> String {
        guard result.record.succeeded else { return result.toolOutputJSON }
        if let evidence = result.knowledgeEvidence, !evidence.passages.isEmpty {
            let text = evidence.promptText(previousPassages: passages)
            for passage in evidence.passages {
                if let origin = documentOrigins.first(where: { $0.passage.matchesSource(of: passage) }) {
                    referencedCalls.insert(origin.callID)
                } else if !passages.contains(where: { $0.matchesSource(of: passage) }) {
                    documentOrigins.append((passage, call.id))
                    passages.append(passage)
                }
            }
            return text
        }
        if call.name == "read_webpage" {
            if let id = firstWebpageCall[result.toolOutputJSON],
               let data = try? JSONEncoder().encode(["same_webpage_as_tool_call": id]) {
                referencedCalls.insert(id)
                return String(decoding: data, as: UTF8.self)
            }
            firstWebpageCall[result.toolOutputJSON] = call.id
        }
        return result.toolOutputJSON
    }

    /// Build the wire history from originals so a later reference can restore its full source.
    func compactHistory(_ history: [LLMPromptMessage]) -> [LLMPromptMessage] {
        guard let latestRound = history.lastIndex(where: { $0.role == .assistant }) else { return history }
        var result = history
        for idx in history[..<latestRound].indices {
            let item = history[idx]
            guard item.role == .tool, let id = item.toolCallID, !referencedCalls.contains(id),
                  item.content.count > 4_000 else { continue }
            let excerpt = String(item.content.prefix(4_000)) + "\n…[earlier tool output truncated]"
            result[idx] = LLMPromptMessage(role: .tool, content: excerpt, toolCallID: id, toolName: item.toolName)
        }
        return result
    }

}
