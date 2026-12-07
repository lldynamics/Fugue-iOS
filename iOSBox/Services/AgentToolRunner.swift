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

    private static func singleStringTool(
        name: String,
        description: String,
        parameter: String,
        parameterDescription: String
    ) -> LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: description,
            parametersSchemaJSON: """
            {"type":"object","properties":{"\(parameter)":{"type":"string","description":"\(parameterDescription)"}},"required":["\(parameter)"]}
            """
        )
    }

    static func definitions(
        hasTavilyKey: Bool,
        hasKnowledgeBase: Bool = false,
        mcpTools: [LLMToolDefinition] = []
    ) -> [LLMToolDefinition] {
        var tools: [LLMToolDefinition] = [
            singleStringTool(
                name: "read_webpage",
                description: "Read the main text content of a public HTTPS webpage URL when the user provides a URL or asks to inspect a specific page.",
                parameter: "url",
                parameterDescription: "Public HTTPS webpage URL to read"
            ),
            singleStringTool(
                name: "propose_memory",
                description: "Suggest a concise long-term personal preference or background fact for the user to optionally save (only when the user explicitly states a durable preference or background).",
                parameter: "fact",
                parameterDescription: "Concise user preference or background fact (max 200 chars)"
            )
        ]

        if hasKnowledgeBase {
            tools.insert(
                singleStringTool(
                    name: "search_documents",
                    description: "Search across the user's bound local reference documents (PDFs, EPUBs, Markdown, books) by keywords or question to retrieve exact cited passages.",
                    parameter: "query",
                    parameterDescription: "Focused search terms or question to look up in bound documents"
                ),
                at: 0
            )
        }

        if hasTavilyKey {
            tools.insert(
                singleStringTool(
                    name: "web_search",
                    description: "Search the web for current facts, documentation, news, or verification.",
                    parameter: "query",
                    parameterDescription: "Concise search query (1-400 characters)"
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
            let query = trimmedArg(args, "query")
            guard !query.isEmpty else {
                return failure(call, message: "Missing search query", argumentsSummary: "", resultSummary: String(localized: "缺少搜索词"))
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
                return failure(call, message: error.localizedDescription, argumentsSummary: query, error: error)
            }

        case "search_documents":
            let query = trimmedArg(args, "query")
            guard !query.isEmpty else {
                return failure(call, message: "Missing document search query", argumentsSummary: "", resultSummary: String(localized: "缺少搜索词"))
            }
            guard let knowledgeHandler else {
                return failure(call, message: "No reference documents are bound to this conversation", argumentsSummary: query, resultSummary: String(localized: "未绑定文档"))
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
                return failure(call, message: error.localizedDescription, argumentsSummary: query, error: error)
            }

        case "read_webpage":
            let rawURL = trimmedArg(args, "url")
            guard let url = URL(string: rawURL) else {
                return failure(call, message: "Invalid URL", argumentsSummary: rawURL, resultSummary: String(localized: "无效链接"))
            }
            do {
                try URLReader.validate(url)
                if let webpageApproval {
                    let decision = await webpageApproval(url)
                    if decision == .deny {
                        return failure(call, message: "User declined reading external webpage", argumentsSummary: url.host ?? rawURL, resultSummary: String(localized: "用户已拒绝访问"))
                    }
                }
                let page: ReadablePage
                if let webpageHandler {
                    page = try await webpageHandler(url)
                } else {
                    guard let webpageApproval else {
                        return failure(call, message: "Webpage access requires user approval", argumentsSummary: url.host ?? rawURL, resultSummary: String(localized: "用户已拒绝访问"))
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
                return failure(call, message: error.localizedDescription, argumentsSummary: rawURL, error: error)
            }

        case "propose_memory":
            let fact = trimmedArg(args, "fact")
            guard !fact.isEmpty else {
                return failure(call, message: "Empty memory fact", argumentsSummary: "", resultSummary: String(localized: "内容为空"))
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
            return failure(call, message: "Unsupported tool: \(call.name)", argumentsSummary: call.argumentsJSON, resultSummary: String(localized: "不支持的工具"))
        }
    }

    private static func trimmedArg(_ args: [String: Any], _ key: String) -> String {
        (args[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func failure(
        _ call: LLMToolCall,
        message: String,
        argumentsSummary: String,
        resultSummary: String? = nil,
        error: Error? = nil
    ) -> ExecutionOutput {
        ExecutionOutput(
            toolOutputJSON: jsonError(message),
            record: ToolCallRecord(
                id: call.id,
                name: call.name,
                argumentsSummary: argumentsSummary,
                resultSummary: resultSummary ?? message,
                succeeded: false
            ),
            error: error
        )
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
