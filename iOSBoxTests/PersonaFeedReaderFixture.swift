#if DEBUG
import Foundation
@testable import iOSBox
import FugueCore

struct PersonaFeedReader {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    // Injectable fixture transport only. No default network implementation.
    let fetch: Fetch

    init(fetch: @escaping Fetch) { self.fetch = fetch }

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

    /// Replays an old feed format using the injected test transport.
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
            if let items = try? SubscriptionFeedParser.parse(data, url: finalURL) {
                // Newest dated articles first. A missing date is not an invented timestamp;
                // undated entries, and entries with the same date, keep their source order.
                let ordered = items.enumerated().sorted { lhs, rhs in
                    switch (lhs.element.published, rhs.element.published) {
                    case let (l?, r?) where l != r: return l > r
                    case (.some, nil): return true
                    case (nil, .some): return false
                    default: return lhs.offset < rhs.offset
                    }
                }.map(\.element)
                return (finalURL, ordered)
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

/// Pages the entries already in memory; revealing more never makes another request.
struct PersonaFeedSelection {
    private static let pageSize = 20
    private let entries: [PersonaFeedItem]
    private var limit = Self.pageSize
    var visibleItems: ArraySlice<PersonaFeedItem> { entries.prefix(limit) }
    var hasMore: Bool { limit < entries.count }

    init(items: [PersonaFeedItem] = []) {
        entries = Array(items.prefix(SubscriptionFeedParser.maximumParsedItems))
    }

    mutating func showMore() {
        limit = min(entries.count, limit + Self.pageSize)
    }
}

#endif
