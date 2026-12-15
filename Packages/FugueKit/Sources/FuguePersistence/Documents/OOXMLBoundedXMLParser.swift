import Foundation

public struct OOXMLRelationshipEntry: Sendable {
    public let id: String
    public let type: String
    public let target: String
    public init(id: String, type: String, target: String) {
        self.id = id; self.type = type; self.target = target
    }
}

public final class OOXMLParseControl {
    public init() {}
    private weak var parser: XMLParser?
    public private(set) var abortError: BookImportError?
    public private(set) var stoppedCleanly = false

    public func bind(_ parser: XMLParser) {
        self.parser = parser
    }

    public func abort(with error: BookImportError) {
        guard abortError == nil else { return }
        abortError = error
        parser?.abortParsing()
    }

    public func stopCleanly() {
        guard abortError == nil else { return }
        stoppedCleanly = true
        parser?.abortParsing()
    }
}

private final class OOXMLParserDelegate: NSObject, XMLParserDelegate {
    private let control: OOXMLParseControl
    private let onStart: (String, [String: String]) -> Void
    private let onChars: (String) -> Void
    private let onEnd: (String) -> Void
    private var depth = 0
    private(set) var aborted = false

    init(
        control: OOXMLParseControl,
        onStart: @escaping (String, [String: String]) -> Void,
        onChars: @escaping (String) -> Void,
        onEnd: @escaping (String) -> Void
    ) {
        self.control = control
        self.onStart = onStart
        self.onChars = onChars
        self.onEnd = onEnd
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        guard control.abortError == nil, !control.stoppedCleanly else { return }
        depth += 1
        guard depth <= OOXMLPackageLimits.maxXMLDepth, !Task.isCancelled else {
            aborted = true
            parser.abortParsing()
            return
        }
        let name = elementName.split(separator: ":").last?.lowercased() ?? ""
        onStart(name, attributeDict)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !aborted, control.abortError == nil, !control.stoppedCleanly, !Task.isCancelled else {
            if control.abortError == nil && !control.stoppedCleanly {
                aborted = true
                parser.abortParsing()
            }
            return
        }
        onChars(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard control.abortError == nil, !control.stoppedCleanly else { return }
        let name = elementName.split(separator: ":").last?.lowercased() ?? ""
        onEnd(name)
        if depth > 0 { depth -= 1 }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        aborted = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        aborted = true
        parser.abortParsing()
    }
}

/// Hardened SAX XML parser rejecting DTDs, entity declarations, external entities, and excessive nesting depth.
public enum OOXMLBoundedXMLParser {
    /// Collapse whitespace without allocating an array for every word.
    public static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(min(text.utf8.count, 1_024 * 1_024))
        var needsSpace = false
        for character in text {
            if character.isWhitespace {
                if !result.isEmpty { needsSpace = true }
            } else {
                if needsSpace { result.append(" "); needsSpace = false }
                result.append(character)
            }
        }
        return result
    }

    public static func attr(_ attrs: [String: String], _ name: String) -> String? {
        if let exact = attrs[name] { return exact }
        let target = name.lowercased()
        for (key, value) in attrs {
            let local = key.split(separator: ":").last?.lowercased() ?? key.lowercased()
            if local == target { return value }
        }
        return nil
    }

    public static func parse(
        _ data: Data,
        control: OOXMLParseControl = OOXMLParseControl(),
        onStart: @escaping (String, [String: String]) -> Void,
        onChars: @escaping (String) -> Void = { _ in },
        onEnd: @escaping (String) -> Void = { _ in }
    ) throws {
        try Task.checkCancellation()
        let probe = String(decoding: data.prefix(8_192), as: UTF8.self).uppercased()
        if probe.contains("<!ENTITY") || probe.contains("<!DOCTYPE") {
            throw BookImportError.invalidBook
        }
        let parser = XMLParser(data: data)
        control.bind(parser)
        let delegate = OOXMLParserDelegate(control: control, onStart: onStart, onChars: onChars, onEnd: onEnd)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let succeeded = parser.parse()
        if let customError = control.abortError {
            throw customError
        }
        if control.stoppedCleanly {
            try Task.checkCancellation()
            return
        }
        guard succeeded, parser.parserError == nil, !delegate.aborted else {
            try Task.checkCancellation()
            throw BookImportError.invalidBook
        }
    }

    public static func parseRels(_ data: Data, basePart: String) throws -> [OOXMLRelationshipEntry] {
        var list: [OOXMLRelationshipEntry] = []
        let control = OOXMLParseControl()
        try parse(data, control: control) { name, attrs in
            guard name == "relationship" else { return }
            if attr(attrs, "TargetMode")?.lowercased() == "external" { return }
            guard let id = attr(attrs, "Id"),
                  let rawTarget = attr(attrs, "Target"),
                  let resolved = OOXMLPackageReader.resolvePackagePath(rawTarget, relativeTo: basePart),
                  list.count < OOXMLPackageLimits.maxEntryCount else {
                control.abort(with: .invalidBook)
                return
            }
            list.append(OOXMLRelationshipEntry(id: id, type: attr(attrs, "Type") ?? "", target: resolved))
        }
        return list
    }
}
