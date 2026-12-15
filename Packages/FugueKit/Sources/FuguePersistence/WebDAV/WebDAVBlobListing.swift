import Foundation

/// Only positive file entries can replace an individual HEAD. Unlisted names still go through HEAD.
public final class WebDAVBlobListing: NSObject, XMLParserDelegate {
    private let directory: URL
    private let wanted: Set<String>?
    public struct File: Sendable, Equatable {
        public let etag: String?
        public init(etag: String?) { self.etag = etag }
    }
    private var files: [String: File] = [:]
    private var propertyTag: String?
    private var confirmedTag: String?
    private var ambiguousTag = false
    private var invalid = false
    private var path: [String] = []
    private var href: String?
    private var text = ""
    private var fileProperty = false
    private var successfulProperty = false
    private var confirmedFile = false
    private var ambiguousResponse = false

    private init(directory: URL, wanted: Set<String>?) {
        self.directory = directory
        self.wanted = wanted
    }

    public static func files(in data: Data, directory: URL, wanted: Set<String>? = nil) -> [String: File] {
        let reader = WebDAVBlobListing(directory: directory, wanted: wanted)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, !reader.invalid else { return [:] }
        return reader.files
    }

    private static let response = ["multistatus", "response"]
    private static let hrefPath = response + ["href"]
    private static let propstat = response + ["propstat"]
    private static let statusPath = propstat + ["status"]
    private static let etagPath = propstat + ["prop", "getetag"]
    private static let resourceType = propstat + ["prop", "resourcetype"]

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(namespaceURI == "DAV:" ? elementName : "")
        guard path.count <= 32, !Task.isCancelled else { abort(parser); return }
        if path == Self.response {
            href = nil
            confirmedFile = false
            confirmedTag = nil
            ambiguousTag = false
            ambiguousResponse = false
        } else if path == Self.propstat {
            fileProperty = false
            propertyTag = nil
            successfulProperty = false
        } else if path == Self.resourceType {
            fileProperty = true
        } else if path.starts(with: Self.resourceType) {
            fileProperty = false // Collections and nonempty resource types use the per-file check.
        } else if path == Self.hrefPath || path == Self.statusPath || path == Self.etagPath {
            text = ""
        } else if path == Self.response + ["status"] {
            ambiguousResponse = true
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path == Self.resourceType, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fileProperty = false
        }
        guard path == Self.hrefPath || path == Self.statusPath || path == Self.etagPath else { return }
        guard text.utf8.count + string.utf8.count <= 8192 else { abort(parser); return }
        text += string
    }

    public func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { path.removeLast() }
        if path == Self.hrefPath {
            if href != nil { ambiguousResponse = true }
            href = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if path == Self.etagPath {
            if propertyTag != nil { ambiguousTag = true }
            propertyTag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if path == Self.statusPath {
            let parts = text.split(whereSeparator: \.isWhitespace)
            successfulProperty = parts.count >= 2 && parts[0].hasPrefix("HTTP/") && parts[1] == "200"
        } else if path == Self.propstat {
            confirmedFile = confirmedFile || (successfulProperty && fileProperty)
            if successfulProperty, let propertyTag {
                if confirmedTag != nil { ambiguousTag = true }
                confirmedTag = propertyTag
            }
        } else if path == Self.response, confirmedFile, !ambiguousResponse, let href,
                  let url = URL(string: href, relativeTo: directory)?.absoluteURL {
            let name = url.lastPathComponent
            if wanted.map({ $0.contains(name) }) ?? true, url == directory.appendingPathComponent(name, isDirectory: false) {
                let usable = files[name] == nil && !ambiguousTag && WebDAVSyncService.isStrongETag(confirmedTag)
                files[name] = File(etag: usable ? confirmedTag : nil)
            }
        }
    }

    private func abort(_ parser: XMLParser) {
        invalid = true
        parser.abortParsing()
    }

    public func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { abort(parser) }
    public func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { abort(parser) }
}
