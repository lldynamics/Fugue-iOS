import Foundation

struct PersonaFeedReader {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    var fetch: Fetch = { request in
        guard let origin = request.url else { throw PersonaError.invalidFeed }
        return try await URLReader.fetch(request, authorizeRedirect: { Self.isSameOrigin(origin, $0) })
    }

    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lScheme = lhs.scheme?.lowercased(),
              let rScheme = rhs.scheme?.lowercased(),
              lScheme == rScheme,
              let lHost = lhs.host?.lowercased(),
              let rHost = rhs.host?.lowercased(),
              lHost == rHost else {
            return false
        }
        return effectivePort(of: lhs) == effectivePort(of: rhs)
    }

    private static func effectivePort(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Reads public articles only when the user chooses a blog in the reference material importer.
    func blogEntries(at address: URL) async throws -> (url: URL, items: [PersonaFeedItem]) {
        var url = address
        for attempt in 0...1 {
            try URLReader.validate(url)
            var request = URLRequest(url: url)
            request.setValue("application/atom+xml, application/rss+xml, application/xml, text/xml, text/html;q=0.5", forHTTPHeaderField: "Accept")
            let (data, response) = try await fetch(request)
            let finalURL = response.url ?? url
            try URLReader.validate(finalURL)
            guard Self.isSameOrigin(finalURL, address) else { throw PersonaError.invalidFeed }
            if var items = try? SubscriptionFeedParser.parse(data, url: finalURL) {
                if items.allSatisfy({ $0.published != nil }) {
                    items.sort { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
                }
                return (finalURL, items)
            }
            guard attempt == 0,
                  let discovered = SubscriptionFeedParser.discover(in: URLReader.decode(data, charset: response.textEncodingName), at: finalURL),
                  discovered != finalURL,
                  Self.isSameOrigin(discovered, finalURL) else { throw PersonaError.invalidFeed }
            url = discovered
        }
        throw PersonaError.invalidFeed
    }
}
