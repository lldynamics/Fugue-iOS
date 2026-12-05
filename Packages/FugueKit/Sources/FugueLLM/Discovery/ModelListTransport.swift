import Foundation
import FugueCore

public enum ModelListTransport {
    public static let maximumEntries = 10_000

    public static func json(for request: URLRequest, session: URLSession) async throws -> Any {
        try await readJSON(for: request, session: session, maximumBytes: 4 * 1024 * 1024).value
    }

    private static func readJSON(
        for request: URLRequest,
        session: URLSession,
        maximumBytes: Int
    ) async throws -> (value: Any, byteCount: Int) {
        try Task.checkCancellation()
        guard maximumBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        var fresh = request
        fresh.cachePolicy = .reloadIgnoringLocalCacheData
        fresh.timeoutInterval = 30
        let data = try await boundedData(for: fresh, session: session, maximumBytes: maximumBytes)
        try validateStructure(data)
        return (try JSONSerialization.jsonObject(with: data), data.count)
    }

    public static func boundedData(
        for request: URLRequest,
        session: URLSession,
        maximumBytes: Int
    ) async throws -> Data {
        do {
            let (data, response) = try await BoundedHTTPDataReader.data(
                for: request,
                session: session,
                maxBytes: maximumBytes,
                errorMaxBytes: 32_768,
                truncateErrorBody: true,
                redirectPolicy: .sameOrigin
            )
            try LLMHTTPPolicy.validateHTTPResponse(response, errorData: data)
            return data
        } catch BoundedHTTPDataError.payloadTooLarge {
            throw URLError(.dataLengthExceedsMaximum)
        } catch BoundedHTTPDataError.nonHTTPResponse {
            throw URLError(.badServerResponse)
        }
    }

    private static func validateStructure(_ data: Data) throws {
        var depth = 0
        var separators = 0
        var inString = false
        var escaped = false
        for (index, byte) in data.enumerated() {
            if index & 16_383 == 0 { try Task.checkCancellation() }
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                continue
            }
            switch byte {
            case 34: inString = true
            case 91, 123:
                depth += 1
                separators += 1
            case 93, 125:
                depth -= 1
                guard depth >= 0 else { throw URLError(.cannotParseResponse) }
            case 44, 58: separators += 1
            default: break
            }
            guard depth <= 64, separators <= 100_000 else { throw URLError(.dataLengthExceedsMaximum) }
        }
    }

    public static func pages(
        request: URLRequest,
        session: URLSession,
        itemsKey: String,
        cursorName: String,
        parse: ([String: Any], [[String: Any]]) throws -> (models: [ModelSpec], next: String?)
    ) async throws -> [ModelSpec] {
        guard let url = request.url else { throw URLError(.badURL) }
        var pageRequest = request
        var models: [ModelSpec] = []
        var ids = Set<String>()
        var cursors = Set<String>()
        var remainingBytes = 12 * 1024 * 1024
        var remainingEntries = maximumEntries
        while true {
            let result = try await readJSON(
                for: pageRequest,
                session: session,
                maximumBytes: min(remainingBytes, 4 * 1024 * 1024)
            )
            remainingBytes -= result.byteCount
            guard let object = result.value as? [String: Any], let rows = object[itemsKey] as? [Any] else {
                throw URLError(.cannotParseResponse)
            }
            guard rows.count <= remainingEntries else { throw URLError(.dataLengthExceedsMaximum) }
            remainingEntries -= rows.count
            guard let modelRows = rows as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            let page = try parse(object, modelRows)
            models.append(contentsOf: page.models.filter { ids.insert($0.id).inserted })
            guard let cursor = page.next, !cursor.isEmpty else { return models }
            guard cursors.count < 100, cursors.insert(cursor).inserted,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let value = cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) else {
                throw URLError(.cannotParseResponse)
            }
            var items = (components.percentEncodedQueryItems ?? []).filter { $0.name.removingPercentEncoding != cursorName }
            items.append(URLQueryItem(name: cursorName, value: value))
            components.percentEncodedQueryItems = items
            guard let nextURL = components.url else { throw URLError(.badURL) }
            pageRequest.url = nextURL
        }
    }
}
