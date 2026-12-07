import Foundation
import FugueCore
import Synchronization

public extension ProviderPricing {
    private static let publicSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    private static let openAITableCache = Mutex<(fetchedAt: Date, table: [String: ProviderPricing])?>(nil)
    private static let openAITableTTL: TimeInterval = 30 * 60
    private static let defaultProtocolClasses: Set<ObjectIdentifier> = Set(
        (URLSessionConfiguration.ephemeral.protocolClasses ?? []).map { ObjectIdentifier($0) }
    )

    /// Manual lookup also works for keys that may chat but cannot list account models.
    static func publishedModel(id: String, baseURL: String, session: URLSession? = nil) async throws -> ModelSpec? {
        let activeSession = session ?? publicSession
        if URLComponents(string: baseURL)?.host?.lowercased() == "api.openai.com" {
            let prices = try await fetchOpenAI(session: activeSession)
            guard let price = prices[id] else { return nil }
            var model = ModelSpec(id: id)
            price.apply(to: &model)
            return model
        }
        guard OpenAICompatibleAdapter.isOpenRouter(baseURL) else { return nil }
        let directory = try await OpenAICompatibleAdapter.fetchModels(
            baseURL: "https://openrouter.ai/api/v1",
            apiKey: "",
            customHeaders: [],
            session: activeSession
        )
        return directory.first { $0.id == id && $0.priceSource != nil }
    }

    static func fetchOpenAI(session: URLSession) async throws -> [String: ProviderPricing] {
        let allowCache = (session.configuration.protocolClasses ?? []).allSatisfy {
            defaultProtocolClasses.contains(ObjectIdentifier($0))
        }
        if allowCache,
           let cached = openAITableCache.withLock({ $0 }),
           Date().timeIntervalSince(cached.fetchedAt) < openAITableTTL {
            return cached.table
        }
        // Public documentation. Start a fresh request so provider headers never leave the API endpoint.
        var request = URLRequest(url: URL(string: "https://developers.openai.com/api/docs/pricing.md")!)
        request.timeoutInterval = 6
        let data = try await ModelListTransport.boundedData(for: request, session: session, maximumBytes: 512 * 1024)
        let parsed = openAIStandardTable(String(decoding: data, as: UTF8.self))
        if allowCache && !parsed.isEmpty {
            openAITableCache.withLock { $0 = (Date(), parsed) }
        }
        return parsed
    }
}
