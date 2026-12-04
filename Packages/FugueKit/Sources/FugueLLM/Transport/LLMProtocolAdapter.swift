import Foundation
import FugueCore

public protocol LLMProtocolAdapter: Sendable {
    var protocolType: APIProtocolType { get }

    func streamChat(
        _ request: LLMChatRequest,
        capabilityCache: GatewayCapabilityCache,
        keyRouter: APIKeyPoolRouter,
        session: URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error>

    func fetchModels(
        baseURL: String,
        apiKey: String,
        customHeaders: [CustomHeader],
        session: URLSession
    ) async throws -> [ModelSpec]
}

public struct ClosureLLMProtocolAdapter: LLMProtocolAdapter {
    public typealias StreamHandler = @Sendable (
        LLMChatRequest,
        GatewayCapabilityCache,
        APIKeyPoolRouter,
        URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error>

    public typealias FetchModelsHandler = @Sendable (
        String,
        String,
        [CustomHeader],
        URLSession
    ) async throws -> [ModelSpec]

    public let protocolType: APIProtocolType
    private let streamHandler: StreamHandler
    private let fetchModelsHandler: FetchModelsHandler

    public init(
        protocolType: APIProtocolType,
        streamChat: @escaping StreamHandler,
        fetchModels: @escaping FetchModelsHandler
    ) {
        self.protocolType = protocolType
        self.streamHandler = streamChat
        self.fetchModelsHandler = fetchModels
    }

    public func streamChat(
        _ request: LLMChatRequest,
        capabilityCache: GatewayCapabilityCache,
        keyRouter: APIKeyPoolRouter,
        session: URLSession
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        streamHandler(request, capabilityCache, keyRouter, session)
    }

    public func fetchModels(
        baseURL: String,
        apiKey: String,
        customHeaders: [CustomHeader],
        session: URLSession
    ) async throws -> [ModelSpec] {
        try await fetchModelsHandler(baseURL, apiKey, customHeaders, session)
    }
}

public enum LLMProtocolAdapterRegistry {
    public static var defaultAdapters: [APIProtocolType: any LLMProtocolAdapter] {
        [
            .openAICompatible: OpenAICompatibleAdapter.protocolAdapter,
            .openAIResponses: OpenAIResponsesAdapter.protocolAdapter,
            .anthropic: AnthropicAdapter.protocolAdapter,
            .gemini: GeminiAdapter.protocolAdapter
        ]
    }
}
