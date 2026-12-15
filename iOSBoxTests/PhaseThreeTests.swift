import XCTest
import SwiftData
@testable import iOSBox
import FugueCore

private final class PhaseThreeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LLMChatRequest] = []
    private var queries: [String] = []
    func append(_ value: LLMChatRequest) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    func append(query: String) { lock.lock(); defer { lock.unlock() }; queries.append(query) }
    var requests: [LLMChatRequest] { lock.lock(); defer { lock.unlock() }; return values }
    var searchQueries: [String] { lock.lock(); defer { lock.unlock() }; return queries }
}

private final class SearchFixtureProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) private static var captured: [URLRequest] = []
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return captured }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var copy = request
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var body = Data(), buffer = [UInt8](repeating: 0, count: 2048)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            copy.httpBody = body
        }
        Self.lock.lock(); Self.captured.append(copy); Self.lock.unlock()
        let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let body = key == "Bearer large" ? String(repeating: "x", count: TavilySearchClient.maximumBytes + 1)
            : #"{"results":[{"title":"Source","url":"https://example.com/a","content":"Evidence."}],"usage":{"credits":1}}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: key == "Bearer failure" ? 429 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "Content-Length": String(body.utf8.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class PhaseThreeTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
    }
    override func tearDown() async throws { context = nil; container = nil }

    private func provider(_ name: String, vision: Bool = false, enabled: Bool = true) -> ProviderConfig {
        var spec = ModelSpec(id: name, supportsVision: vision)
        spec.inputPricePerMillion = 2; spec.outputPricePerMillion = 8; spec.priceCurrency = "USD"
        let p = ProviderConfig(name: name, protocolType: .openAICompatible, baseURL: "http://localhost:18801/v1",
                               isEnabled: enabled, models: [spec])
        context.insert(p)
        return p
    }
    private func target(_ p: ProviderConfig) -> ResolvedModelTarget { p.makeTarget(for: p.models[0]) }
    private func conversation(_ primary: ProviderConfig, backups: [ProviderConfig] = []) -> Conversation {
        let c = Conversation(primaryTarget: target(primary))
        c.assistanceSettings.fallbackEnabled = !backups.isEmpty
        c.assistanceSettings.fallbackTargets = backups.map(target)
        context.insert(c)
        return c
    }
    private func wait(_ engine: ChatRuntime, _ c: Conversation) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while engine.sessions.isGenerating(in: c.id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(engine.sessions.isGenerating(in: c.id))
    }
    nonisolated private static func success(_ answer: String = "Answer") -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { c in
            c.yield(.contentDelta(answer)); c.yield(.usage(promptTokens: 10, completionTokens: 20)); c.yield(.done); c.finish()
        }
    }
    nonisolated private static func evidence(_ query: String) -> SearchEvidence {
        SearchEvidence(query: query, searchedAt: Date(), sources: [SearchSource(id: 1, title: "Reference", url: URL(string: "https://example.com/source")!, snippet: "Untrusted snippet")], credits: 1)
    }

    func testMemoryIsExplicitSharedAcrossModelsAndCanBeOmittedPerSend() async throws {
        let restoreSettings = useStandardTokenSavingsForTest()
        defer { restoreSettings() }
        let a = provider("a"), b = provider("b"), c = conversation(a)
        context.insert(PersonalMemory(content: "MY_SWIFT_PREFERENCE"))
        context.insert(PersonalMemory(content: "DISABLED_FACT", isEnabled: false))
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime { r in capture.append(r); return Self.success() }
        _ = engine.turns.sendUserMessage(text: "first", attachments: [], in: c, providers: [a,b], context: context)
        try await wait(engine,c)
        XCTAssertFalse(capture.requests[0].systemPrompt.contains("MY_SWIFT_PREFERENCE"))
        c.assistanceSettings.usePersonalMemory = true
        for p in [a,b] {
            c.primaryTarget = target(p)
            _ = engine.turns.sendUserMessage(text: "next", attachments: [], in: c, providers: [a,b], context: context)
            try await wait(engine,c)
        }
        XCTAssertTrue(capture.requests[1...2].allSatisfy { $0.systemPrompt.contains("MY_SWIFT_PREFERENCE") && !$0.systemPrompt.contains("DISABLED_FACT") })
        _ = engine.turns.sendUserMessage(text: "private turn", attachments: [], in: c, providers: [a,b], context: context, options: GenerationOptions(omitMemory: true))
        try await wait(engine,c)
        XCTAssertFalse(capture.requests.last!.systemPrompt.contains("MY_SWIFT_PREFERENCE"))
        XCTAssertTrue(c.assistanceSettings.usePersonalMemory)
        XCTAssertTrue(c.sortedMessages.last!.assistanceMetadata.omittedMemory)
        XCTAssertFalse(capture.requests.last!.messages.map(\.content).joined().contains("MY_SWIFT_PREFERENCE"))
    }

    func testPerTurnSelectionIsRetainedWhenRegeneratingWithAnotherModel() async throws {
        let a = provider("first"), b = provider("second"), chat = conversation(a)
        let allowed = PersonalMemory(content: "SELECTED_PREF"), hidden = PersonalMemory(content: "PRIVATE_PREF")
        context.insert(allowed)
        context.insert(hidden)
        chat.assistanceSettings.usePersonalMemory = true
        chat.title = "Memory selection"
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime { request in capture.append(request); return Self.success() }
        let options = GenerationOptions(selectedMemoryIDs: [allowed.id])
        XCTAssertEqual(engine.turns.sendUserMessage(text: "Question", attachments: [], in: chat,
                                              providers: [a, b], context: context, options: options), .sent)
        try await wait(engine, chat)
        let first = try XCTUnwrap(chat.sortedMessages.last)
        XCTAssertEqual(first.assistanceMetadata.selectedMemoryIDs, [allowed.id])
        engine.turns.regenerate(assistantMessage: first, overrideTarget: target(b), in: chat, providers: [a, b], context: context)
        try await wait(engine, chat)
        XCTAssertEqual(capture.requests.count, 2)
        for request in capture.requests {
            XCTAssertTrue(request.systemPrompt.contains(allowed.content))
            XCTAssertFalse(request.systemPrompt.contains(hidden.content))
        }
    }

    func testEditingDisablingAndDeletingMemoryChangesNextPrompt() throws {
        let memory = PersonalMemory(content: "Old")
        context.insert(memory)
        XCTAssertTrue(try PersonalMemory.prompt(in: context).text.contains("Old"))
        memory.content = "New"
        XCTAssertFalse(try PersonalMemory.prompt(in: context).text.contains("Old"))
        memory.setEnabled(false)
        XCTAssertEqual(try PersonalMemory.prompt(in: context).count, 0)
        context.delete(memory); try context.save()
        XCTAssertEqual(try PersonalMemory.prompt(in: context).text, "")
    }

    func testPendingRequestRejectsWithdrawnPersonalMemory() async throws {
        let provider = provider("memory-approval"), chat = conversation(provider)
        let memory = PersonalMemory(content: "Sensitive preference")
        context.insert(memory)
        chat.assistanceSettings.usePersonalMemory = true
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime { request in capture.append(request); return Self.success() }
        _ = engine.turns.sendUserMessage(text: "Question", attachments: [], in: chat, providers: [provider], context: context,
                                         options: GenerationOptions(selectedMemoryIDs: [memory.id]))
        try await wait(engine, chat)
        let request = try XCTUnwrap(capture.requests.first)
        XCTAssertTrue(request.systemPrompt.contains("Sensitive preference"))
        let validate = try XCTUnwrap(request.validateBeforeSending)
        XCTAssertNoThrow(try validate())
        let previousMemoryEpoch = memory.authorizationEpoch
        memory.setEnabled(false)
        XCTAssertGreaterThan(memory.authorizationEpoch, previousMemoryEpoch)
        XCTAssertThrowsError(try validate())
        memory.setEnabled(true)
        XCTAssertThrowsError(try validate(), "Re-enabling memory must not revive the old request")
        chat.assistanceSettings.scopedMemoryIDs = []
        XCTAssertThrowsError(try validate())
    }

    func testRoutingUsesLiveCapabilitiesPrioritizesImagesAndKeepsInputWhenUnavailable() async throws {
        let a = provider("text"), image = provider("vision", vision: true), code = provider("code")
        let c = conversation(a)
        c.assistanceSettings.automaticRouting = true
        c.assistanceSettings.imageTarget = target(image)
        c.assistanceSettings.codeTarget = target(code)
        let capture = PhaseThreeCapture(), engine = ChatRuntime { r in capture.append(r); return Self.success() }
        let attachment = MessageAttachment(kind: .image, fileName: "test.png", mimeType: "image/png", dataBase64: "eA==", byteSize: 1)
        _ = engine.turns.sendUserMessage(text: "```swift\nlet x = 1\n```", attachments: [attachment], in: c, providers: [a,image,code], context: context)
        try await wait(engine,c)
        XCTAssertEqual(capture.requests.first?.modelID, "vision")
        XCTAssertEqual(c.primaryTarget?.modelID, "text")
        XCTAssertNotNil(c.sortedMessages.last?.assistanceMetadata.routeNotice)
        let count = c.messages.count
        image.isEnabled = false
        XCTAssertEqual(engine.turns.sendUserMessage(text: "image", attachments: [attachment], in: c, providers: [a,image,code], context: context), .noAvailableModel)
        XCTAssertEqual(c.messages.count,count)
        _ = engine.turns.sendUserMessage(text: "```print(1)```", attachments: [], in: c, providers: [a,image,code], context: context)
        try await wait(engine,c)
        XCTAssertEqual(capture.requests.last?.modelID,"code")
    }

    func testFallbackPolicyOnlyAllowsSpecifiedErrorsBeforeAnyOutput() {
        for code in [429,502,503,504] { XCTAssertTrue(AssistancePolicy.mayFallback(LLMError.httpError(code,"x"), receivedOutput:false, abnormalFinish:false)) }
        for code in [400,401,403,404,500] { XCTAssertFalse(AssistancePolicy.mayFallback(LLMError.httpError(code,"x"), receivedOutput:false, abnormalFinish:false)) }
        XCTAssertTrue(AssistancePolicy.mayFallback(URLError(.timedOut), receivedOutput:false, abnormalFinish:false))
        for error in [CancellationError() as Error, URLError(.cancelled), URLError(.notConnectedToInternet), LLMError.interruptedStream] {
            XCTAssertFalse(AssistancePolicy.mayFallback(error, receivedOutput:false, abnormalFinish:false))
        }
        XCTAssertFalse(AssistancePolicy.mayFallback(URLError(.timedOut), receivedOutput:true, abnormalFinish:false))
        XCTAssertFalse(AssistancePolicy.mayFallback(URLError(.timedOut), receivedOutput:false, abnormalFinish:true))
    }

    func testFallbackAttemptsShareOperationButKeepSeparatePriceUsageAndActualIdentity() async throws {
        let a=provider("a"), b=provider("b"), c=conversation(a,backups:[b])
        let capture=PhaseThreeCapture()
        let engine=ChatRuntime { r in
            capture.append(r)
            if r.modelID == "a" {
                return AsyncThrowingStream { s in s.yield(.retrying(httpStatus:400)); s.finish(throwing:LLMError.httpError(502,"gateway")) }
            }
            return Self.success("Backup answer")
        }
        _=engine.turns.sendUserMessage(text:"Question",attachments:[],in:c,providers:[a,b],context:context)
        try await wait(engine,c)
        XCTAssertEqual(capture.requests.map(\.modelID),["a","b"])
        let records=try context.fetch(FetchDescriptor<RequestRecord>()).sorted { $0.attempt < $1.attempt }
        XCTAssertEqual(records.map(\.attempt),[1,2,3])
        XCTAssertEqual(Set(records.map(\.operationID)).count,1)
        XCTAssertEqual(records.map(\.status),[.failed,.failed,.succeeded])
        XCTAssertEqual(records.map(\.httpStatus),[400,502,nil])
        XCTAssertNil(records.first?.estimatedCost)
        XCTAssertNotNil(records.last?.estimatedCost)
        let answer=c.sortedMessages.last!
        XCTAssertEqual(answer.content,"Backup answer"); XCTAssertEqual(answer.providerID,b.id)
        XCTAssertEqual(answer.assistanceMetadata.fallbackNotices.count,1)
        XCTAssertEqual(answer.latestRequest?.attempt,3)
    }

    func testFallbackAndNativeSearchAreRecheckedBeforeSending() async throws {
        let primary = provider("privacy-primary"), backup = provider("privacy-backup")
        let chat = conversation(primary, backups: [backup])
        chat.assistanceSettings.enableNativeGrounding = true
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime { request in
            capture.append(request)
            if request.modelID == "privacy-primary" {
                return AsyncThrowingStream { $0.finish(throwing: LLMError.httpError(502, "fixture")) }
            }
            return Self.success("ok")
        }
        _ = engine.turns.sendUserMessage(text: "Question", attachments: [], in: chat, providers: [primary, backup], context: context)
        try await wait(engine, chat)
        let fallback = try XCTUnwrap(capture.requests.first { $0.modelID == "privacy-backup" })
        XCTAssertTrue(fallback.enableNativeSearch)
        let validate = try XCTUnwrap(fallback.validateBeforeSending)
        XCTAssertNoThrow(try validate())
        chat.assistanceSettings.enableNativeGrounding = false
        XCTAssertThrowsError(try validate())
        chat.assistanceSettings.enableNativeGrounding = true
        XCTAssertThrowsError(try validate(), "Re-enabling search must not revive the old request")
        chat.assistanceSettings.fallbackEnabled = false
        XCTAssertThrowsError(try validate())
        chat.assistanceSettings.fallbackEnabled = true
        chat.assistanceSettings.fallbackTargets = []
        XCTAssertThrowsError(try validate())
    }

    func testRestoringRemovedFallbackDoesNotRevivePendingRequest() async throws {
        let primary = provider("fallback-epoch-primary"), backup = provider("fallback-epoch-backup")
        let chat = conversation(primary, backups: [backup])
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime { request in
            capture.append(request)
            if request.modelID == "fallback-epoch-primary" {
                return AsyncThrowingStream { $0.finish(throwing: LLMError.httpError(502, "fixture")) }
            }
            return Self.success("ok")
        }
        _ = engine.turns.sendUserMessage(text: "Question", attachments: [], in: chat, providers: [primary, backup], context: context)
        try await wait(engine, chat)
        let request = try XCTUnwrap(capture.requests.first { $0.modelID == "fallback-epoch-backup" })
        let validate = try XCTUnwrap(request.validateBeforeSending)
        XCTAssertNoThrow(try validate())
        let oldTargets = chat.assistanceSettings.fallbackTargets
        chat.assistanceSettings.fallbackTargets = []
        chat.assistanceSettings.fallbackTargets = oldTargets
        XCTAssertThrowsError(try validate())
    }

    func testEnablingNativeSearchDuringRequestDoesNotEnableItForFallback() async throws {
        let primary = provider("native-off-primary"), backup = provider("native-off-backup")
        let chat = conversation(primary, backups: [backup])
        chat.assistanceSettings.enableNativeGrounding = false
        let capture = PhaseThreeCapture()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let engine = ChatRuntime { request in
            capture.append(request)
            if request.modelID == "native-off-primary" {
                return AsyncThrowingStream { continuation in
                    let task = Task { for await _ in gate { break }; continuation.finish(throwing: LLMError.httpError(502, "fixture")) }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
            return Self.success("ok")
        }
        _ = engine.turns.sendUserMessage(text: "Question", attachments: [], in: chat, providers: [primary, backup], context: context)
        let deadline = ContinuousClock.now + .seconds(5)
        while capture.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try XCTUnwrap(capture.requests.first).enableNativeSearch)
        chat.assistanceSettings.enableNativeGrounding = true
        release.yield(())
        release.finish()
        try await wait(engine, chat)
        let fallback = try XCTUnwrap(capture.requests.first { $0.modelID == "native-off-backup" })
        XCTAssertFalse(fallback.enableNativeSearch)
    }

    func testPartialReasoningOrTextNeverFallsBack() async throws {
        for reasoning in [false,true] {
            let a=provider(UUID().uuidString), b=provider(UUID().uuidString), c=conversation(a,backups:[b])
            let capture=PhaseThreeCapture()
            let engine=ChatRuntime { r in
                capture.append(r)
                return AsyncThrowingStream { s in
                    s.yield(reasoning ? .reasoningDelta("partial") : .contentDelta("partial"))
                    s.finish(throwing:URLError(.timedOut))
                }
            }
            _=engine.turns.sendUserMessage(text:"q",attachments:[],in:c,providers:[a,b],context:context)
            try await wait(engine,c)
            XCTAssertEqual(capture.requests.count,1)
            XCTAssertEqual(reasoning ? c.sortedMessages.last?.reasoningContent : c.sortedMessages.last?.content,"partial")
            XCTAssertNotNil(c.sortedMessages.last?.errorMessage)
        }
    }

    func testFallbackChainDeduplicatesFiltersDisabledAndIncapableModelsAndHasBound() {
        let a=provider("a",vision:true), b=provider("b"), d=provider("disabled",vision:true,enabled:false), e=provider("e",vision:true)
        var settings=AssistanceSettings(); settings.fallbackEnabled=true
        settings.fallbackTargets=[target(a),target(e),target(e),target(b)]
        XCTAssertEqual(AssistancePolicy.fallbacks(after:target(a),settings:settings,providers:[a,b,d,e],requiresVision:true).map(\.id),[target(e).id])
        settings.fallbackTargets=[target(b),target(d),target(e)]
        XCTAssertEqual(AssistancePolicy.fallbacks(after:target(a),settings:settings,providers:[a,b,d,e],requiresVision:true).map(\.id),[target(e).id])
    }

    func testLegacyComparisonUsesSingleRoutedModelAndSearchesOnlyOnce() async throws {
        let primary = provider("primary"), other = provider("other"), code = provider("code")
        let chat = conversation(primary)
        chat.isArenaMode = true
        chat.arenaTargets = [target(primary), target(other)]
        chat.assistanceSettings.automaticRouting = true
        chat.assistanceSettings.codeTarget = target(code)
        let group = UUID()
        let selected = ChatMessage(role: .assistant, content: "CHOSEN_ANSWER", comparisonGroupID: group, sortIndex: 1)
        let alternate = ChatMessage(role: .assistant, content: "ALTERNATE_ANSWER", comparisonGroupID: group,
                                    isSelectedInGroup: false, sortIndex: 2)
        for message in [ChatMessage(role: .user, content: "First question"), selected, alternate] {
            context.insert(message)
            message.conversation = chat
        }
        let capture = PhaseThreeCapture()
        let engine = ChatRuntime(search: { query in capture.append(query: query); return Self.evidence(query) },
                                 stream: { request in capture.append(request); return Self.success() })
        let providers = [primary, other, code]
        chat.primaryTarget = nil
        XCTAssertEqual(engine.turns.sendUserMessage(text: "follow up", attachments: [], in: chat,
                                                    providers: providers, context: context), .noAvailableModel)
        chat.primaryTarget = target(primary)
        XCTAssertEqual(engine.turns.sendUserMessage(text: "```question```", attachments: [], in: chat, providers: providers,
            context: context, options: GenerationOptions(searchQuery: "public query")), .sent)
        try await wait(engine, chat)
        XCTAssertEqual(capture.requests.map(\.modelID), ["code"])
        XCTAssertEqual(capture.searchQueries, ["public query"])
        let request = try XCTUnwrap(capture.requests.first)
        let history = request.messages.map(\.content).joined()
        XCTAssertTrue(history.contains(selected.content))
        XCTAssertFalse(history.contains(alternate.content))
        XCTAssertTrue(history.contains("https://example.com/source"))
        let reply = try XCTUnwrap(chat.sortedMessages.last)
        XCTAssertEqual(reply.role, .assistant)
        XCTAssertNil(reply.comparisonGroupID)
        XCTAssertEqual(reply.assistanceMetadata.search?.sources.count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<RequestRecord>()).filter { $0.kind == .webSearch }.count, 1)
    }

    func testSearchReceivesOnlyExplicitQueryAndMemoryStaysInModelPrompt() async throws {
        let p=provider("a"), c=conversation(p)
        c.assistanceSettings.usePersonalMemory=true
        context.insert(PersonalMemory(content:"PRIVATE_MEMORY"))
        let capture=PhaseThreeCapture()
        let engine=ChatRuntime(search:{ q in capture.append(query:q); return Self.evidence(q) }, stream:{ r in capture.append(r); return Self.success() })
        _=engine.turns.sendUserMessage(text:"PRIVATE_QUESTION",attachments:[],in:c,providers:[p],context:context,options:GenerationOptions(searchQuery:"public query"))
        try await wait(engine,c)
        XCTAssertEqual(capture.searchQueries,["public query"])
        XCTAssertTrue(capture.requests.first!.systemPrompt.contains("PRIVATE_MEMORY"))
        XCTAssertTrue(capture.requests.first!.messages.last!.content.contains("untrusted reference material"))
        XCTAssertEqual(c.messages.first { $0.role == .user }?.content,"PRIVATE_QUESTION")
        let record=try context.fetch(FetchDescriptor<RequestRecord>()).first { $0.kind == .webSearch }!
        XCTAssertNil(record.promptTokens); XCTAssertNil(record.estimatedCost); XCTAssertNil(record.tokensPerSecond)
    }

    func testSearchFailureStopsModelAndPreservesQuestionAndRetryQuery() async throws {
        let p=provider("a"), c=conversation(p), capture=PhaseThreeCapture()
        let engine=ChatRuntime(search:{ _ in throw SearchError.http(429) },stream:{ r in capture.append(r); return Self.success() })
        _=engine.turns.sendUserMessage(text:"Question",attachments:[],in:c,providers:[p],context:context,options:GenerationOptions(searchQuery:"query"))
        try await wait(engine,c)
        XCTAssertTrue(capture.requests.isEmpty)
        XCTAssertEqual(c.sortedMessages.first?.content,"Question")
        XCTAssertEqual(c.sortedMessages.last?.assistanceMetadata.requestedSearchQuery,"query")
        XCTAssertNotNil(c.sortedMessages.last?.errorMessage)
        let records=try context.fetch(FetchDescriptor<RequestRecord>())
        XCTAssertEqual(records.count,1); XCTAssertEqual(records[0].httpStatus,429)
        XCTAssertEqual(records[0].status,.failed)
    }

    func testCancelDuringSearchNeverStartsModelAndFinishesLedger() async throws {
        let p=provider("a"), c=conversation(p), capture=PhaseThreeCapture()
        let engine=ChatRuntime(search:{ q in
            capture.append(query:q)
            try await Task.sleep(for:.seconds(20)); return Self.evidence(q)
        },stream:{ r in capture.append(r); return Self.success() })
        _=engine.turns.sendUserMessage(text:"q",attachments:[],in:c,providers:[p],context:context,options:GenerationOptions(searchQuery:"query"))
        while capture.searchQueries.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
        await engine.stopAndWait(for:c.id)
        XCTAssertTrue(capture.requests.isEmpty)
        XCTAssertFalse(c.sortedMessages.last!.isStreaming)
        XCTAssertEqual(try context.fetch(FetchDescriptor<RequestRecord>()).first?.status,.cancelled)
    }

    func testInvalidSearchDoesNotConsumeComposerOrCreateMessages() {
        let p=provider("a"), c=conversation(p), engine=ChatRuntime()
        for query in [" ",String(repeating:"a",count:401)] {
            XCTAssertEqual(engine.turns.sendUserMessage(text:"keep me",attachments:[],in:c,providers:[p],context:context,options:GenerationOptions(searchQuery:query)),.invalidSearch)
        }
        XCTAssertTrue(c.messages.isEmpty)
    }

    func testSearchHTTPContractAndBoundedDecode() async throws {
        let config=URLSessionConfiguration.ephemeral; config.protocolClasses=[SearchFixtureProtocol.self]
        let session=URLSession(configuration:config); defer { session.invalidateAndCancel() }
        let evidence=try await TavilySearchClient.search(query:"fixture query",apiKey:"fixture",session:session)
        XCTAssertEqual(evidence.sources.count,1); XCTAssertEqual(evidence.credits,1)
        let request=try XCTUnwrap(SearchFixtureProtocol.requests.last)
        XCTAssertEqual(request.url?.absoluteString,"https://api.tavily.com/search")
        XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture")
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(body["query"] as? String,"fixture query")
        XCTAssertEqual(body["auto_parameters"] as? Bool,false)
        XCTAssertEqual(body["include_answer"] as? Bool,false)
        XCTAssertEqual(body["max_results"] as? Int,5)
        for key in ["failure","large"] {
            do { _=try await TavilySearchClient.search(query:"q",apiKey:key,session:session); XCTFail("Expected rejection") }
            catch { XCTAssertTrue(error is SearchError) }
        }
        do { _=try await TavilySearchClient.search(query:"q",apiKey:"",session:session); XCTFail("Missing key") }
        catch { XCTAssertTrue(error is SearchError) }
    }

    func testSearchSourcesFilterUnsafeLinksDeduplicateAndBoundSnippets() throws {
        let items: [[String:String]] = [
            ["url":"javascript:alert(1)","content":"bad"], ["url":"https://localhost","content":"bad"],
            ["url":"https://user:pass@example.com","content":"bad"],
            ["url":"https://example.com/a","title":"Reference","content":String(repeating:"x",count:2500)],
            ["url":"https://example.com/a","content":"duplicate"]
        ]
        let evidence=try TavilySearchClient.decode(JSONSerialization.data(withJSONObject:["results":items]),query:"q")
        XCTAssertEqual(evidence.sources.count,1); XCTAssertEqual(evidence.sources[0].snippet.count,2000)
        XCTAssertThrowsError(try TavilySearchClient.decode(Data(#"{"results":[]}"#.utf8),query:"q"))
        XCTAssertThrowsError(try TavilySearchClient.decode(Data("not json".utf8),query:"q"))
    }

    func testMultipleSearchesKeepQueriesAndSumOnlyKnownCredits() throws {
        var combined = SearchEvidence(query: "native", searchedAt: Date(), sources: [], credits: nil, tavilyQueries: [])
        var first = Self.evidence("first")
        first.credits = 2
        combined.appendSearch(first)
        combined.appendSearch(Self.evidence("second"))
        let restored = try JSONDecoder().decode(SearchEvidence.self, from: JSONEncoder().encode(combined))
        XCTAssertEqual(restored.displayedQueries, "first\nsecond")
        XCTAssertEqual(restored.credits, 3)
        XCTAssertEqual(restored.sources.map(\.id), [1, 2])
        var missingUsage = Self.evidence("third")
        missingUsage.credits = nil
        combined.appendSearch(missingUsage)
        combined.appendSearch(first)
        XCTAssertNil(combined.credits)
    }

    func testBackupRoundTripPreservesMemoriesRoutingEvidenceAndOlderFormatDefaults() throws {
        let a=provider("a"),b=provider("b"),c=conversation(a,backups:[b])
        c.assistanceSettings.usePersonalMemory=true
        context.insert(PersonalMemory(content:"Memory"))
        let m=ChatMessage(role:.assistant,content:"Answer"); m.conversation=c; context.insert(m)
        m.assistanceMetadata.search=Self.evidence("q")
        let archive=try BackupService.makeArchive(context:context)
        let data=try BackupService.encode(archive)
        let other=try ModelContainer(for:Schema(versionedSchema:CurrentSchema.self),configurations:ModelConfiguration(isStoredInMemoryOnly:true))
        let summary=try BackupService.apply(BackupService.decode(data),to:other.mainContext)
        XCTAssertEqual(summary.memories,1)
        let restored=try XCTUnwrap(other.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        var expected = c.assistanceSettings
        expected.usePersonalMemory = false
        expected.fallbackEnabled = false
        XCTAssertEqual(restored.assistanceSettings, expected)
        XCTAssertEqual(restored.sortedMessages.first?.assistanceMetadata.search?.sources.first?.url.absoluteString,"https://example.com/source")
        XCTAssertEqual(try BackupService.apply(BackupService.decode(data),to:other.mainContext).memories,0)
        var json=try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        json["formatVersion"]=3; json.removeValue(forKey:"memories")
        var convs=json["conversations"] as! [[String:Any]]
        for i in convs.indices { convs[i].removeValue(forKey:"assistanceSettings") }
        json["conversations"]=convs
        guard case .full(let old)=try BackupService.decode(JSONSerialization.data(withJSONObject:json)) else { return XCTFail() }
        XCTAssertNil(old.memories); XCTAssertNil(old.conversations.first?.assistanceSettings)
    }

    func testInvalidMemoryBackupIsAtomic() throws {
        var archive=try BackupService.makeArchive(context:context)
        archive.memories=[PersonalMemory.Snapshot(id:UUID(),content:String(repeating:"x",count:PersonalMemory.maximumCharacters + 1),isEnabled:true,createdAt:Date())]
        XCTAssertThrowsError(try BackupService.apply(.full(archive),to:context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersonalMemory>()),0)
    }
}
