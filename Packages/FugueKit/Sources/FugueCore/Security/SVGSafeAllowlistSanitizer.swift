import Foundation

public enum SVGSafeAllowlistSanitizer {
    private static let svgNS = "http://www.w3.org/2000/svg"
    private static let xlinkNS = "http://www.w3.org/1999/xlink"
    private static let maxInputUTF8Bytes = 2 * 1024 * 1024

    private static let allowedElements: [String: String] = {
        let names = [
            "svg", "g", "defs", "symbol", "use", "a", "title", "desc", "metadata", "style", "switch",
            "path", "rect", "circle", "ellipse", "line", "polyline", "polygon",
            "text", "tspan", "textPath",
            "linearGradient", "radialGradient", "stop", "pattern", "clipPath", "mask", "marker",
            "filter", "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite",
            "feConvolveMatrix", "feDiffuseLighting", "feDisplacementMap", "feDropShadow",
            "feFlood", "feFuncA", "feFuncB", "feFuncG", "feFuncR", "feGaussianBlur",
            "feMerge", "feMergeNode", "feMorphology", "feOffset", "fePointLight",
            "feSpecularLighting", "feSpotLight", "feTile", "feTurbulence"
        ]
        return Dictionary(uniqueKeysWithValues: names.map { ($0.lowercased(), $0) })
    }()

    private static let allowedAttributes: [String: String] = {
        let names = [
            "id", "class", "version", "viewBox", "preserveAspectRatio",
            "width", "height", "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry",
            "d", "points", "transform", "pathLength",
            "fill", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-linecap",
            "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
            "stroke-opacity", "opacity", "color", "stop-color", "stop-opacity", "offset",
            "gradientUnits", "gradientTransform", "spreadMethod", "fx", "fy", "fr",
            "patternUnits", "patternContentUnits", "patternTransform",
            "clipPathUnits", "clip-path", "clip-rule", "mask", "maskUnits", "maskContentUnits",
            "marker-start", "marker-mid", "marker-end", "markerWidth", "markerHeight",
            "markerUnits", "refX", "refY", "orient",
            "filter", "filterUnits", "primitiveUnits", "in", "in2", "result", "stdDeviation",
            "dx", "dy", "flood-color", "flood-opacity", "lighting-color", "mode", "type",
            "operator", "k1", "k2", "k3", "k4", "scale", "xChannelSelector", "yChannelSelector",
            "surfaceScale", "specularConstant", "specularExponent", "diffuseConstant",
            "azimuth", "elevation", "pointsAtX", "pointsAtY", "pointsAtZ", "limitingConeAngle",
            "baseFrequency", "numOctaves", "seed", "stitchTiles", "tableValues", "slope",
            "intercept", "amplitude", "exponent", "order", "kernelMatrix", "divisor", "bias",
            "targetX", "targetY", "edgeMode", "preserveAlpha", "radius",
            "font-family", "font-size", "font-weight", "font-style", "font-variant",
            "text-anchor", "dominant-baseline", "alignment-baseline", "baseline-shift",
            "letter-spacing", "word-spacing", "text-decoration", "writing-mode", "direction",
            "unicode-bidi", "textLength", "lengthAdjust", "startOffset",
            "display", "visibility", "overflow", "vector-effect", "paint-order",
            "shape-rendering", "text-rendering", "image-rendering",
            "color-interpolation", "color-interpolation-filters",
            "role", "aria-label", "aria-hidden", "focusable", "style"
        ]
        return Dictionary(uniqueKeysWithValues: names.map { ($0.lowercased(), $0) })
    }()

    private struct NamespaceFrame {
        var defaultNS: String
        var prefixes: [String: String]
        let canonicalElement: String?
        var emittedXlinkNS: Bool = false
        var node: Int = 0
    }

    private struct RenderNode {
        var children: [Int] = []
        var references: [String] = []
    }

    /// Count the work of each instance, including forward references. Keep the walk iterative
    /// and bounded even when a symbol is referenced recursively.
    private static func withinRenderBudget(_ nodes: [RenderNode], ids: [String: Int]) -> Bool {
        var remaining = 65_536
        var stack = [(node: 0, depth: 0, uses: 0)]
        while let item = stack.popLast() {
            guard item.depth <= 128, item.uses <= 16 else { return false }
            let node = nodes[item.node]
            remaining -= node.children.count + node.references.count
            guard remaining >= 0 else { return false }
            for child in node.children { stack.append((child, item.depth + 1, item.uses)) }
            for target in node.references {
                if let child = ids[target] { stack.append((child, item.depth + 1, item.uses + 1)) }
            }
        }
        return true
    }

    private static func acceptsFilterParameter(_ name: String, _ value: String) -> Bool {
        let range: ClosedRange<Double>
        let count: Int
        let integer: Bool
        switch name {
        case "stdDeviation", "radius": (range, count, integer) = (0...64, 2, false)
        case "numOctaves": (range, count, integer) = (1...8, 1, true)
        case "order": (range, count, integer) = (1...15, 2, true)
        case "scale": (range, count, integer) = (-256...256, 1, false)
        case "kernelMatrix": (range, count, integer) = (-65_536...65_536, 225, false)
        default: return true
        }
        let parts = value.split { $0 == "," || $0.isWhitespace }
        return (1...count).contains(parts.count) && parts.allSatisfy {
            guard let number = Double($0), number.isFinite, range.contains(number) else { return false }
            return !integer || number.rounded() == number
        }
    }

    public static func sanitize(_ rawSVG: String) -> String {
        let boundedInput: String
        if rawSVG.utf8.count > maxInputUTF8Bytes {
            let prefixBytes = rawSVG.utf8.prefix(maxInputUTF8Bytes)
            boundedInput = String(decoding: prefixBytes, as: UTF8.self)
        } else {
            boundedInput = rawSVG
        }

        let chars = Array(boundedInput.unicodeScalars)
        let n = chars.count
        var idx = 0
        var out = ""
        out.reserveCapacity(min(boundedInput.utf8.count, 65_536))

        var nsStack: [NamespaceFrame] = [
            NamespaceFrame(defaultNS: svgNS, prefixes: ["svg": svgNS, "xlink": xlinkNS], canonicalElement: nil)
        ]
        var skipStack: [String] = []
        var insideStyleDepth = 0
        var styleBuffer = ""
        var emittedXMLHeader = false
        var hasNonWhitespaceOutput = false
        var nodes = [RenderNode()]
        var ids: [String: Int] = [:]
        var remainingElements = 16_384
        var remainingUses = 256
        var remainingFilters = 32
        var remainingPrimitives = 256

        while idx < n {
            guard nsStack.count <= 96, skipStack.count <= 96 else { return "" }
            if chars[idx] == "<" {
                if insideStyleDepth > 0 {
                    if startsWithCaseInsensitive(chars, at: idx, literal: "<![cdata[") {
                        let start = idx + 9
                        let end = findLiteral(chars, from: start, literal: "]]>")
                        let content = String(String.UnicodeScalarView(chars[start..<(end ?? n)]))
                        styleBuffer.append(content)
                        idx = end.map { $0 + 3 } ?? n
                        continue
                    }
                    if let parsed = parseTag(chars, from: idx), parsed.isClosing {
                        let (_, local) = splitQName(parsed.rawName)
                        if local.lowercased() == "style" {
                            idx = parsed.nextIndex
                            insideStyleDepth = 0
                            let cleanCSS = sanitizeCSSBlock(styleBuffer)
                            styleBuffer.removeAll(keepingCapacity: true)
                            out.append(escapeXMLText(cleanCSS))
                            out.append("</style>")
                            if nsStack.count > 1 { _ = nsStack.popLast() }
                            continue
                        }
                    }
                    styleBuffer.append("<")
                    idx += 1
                    continue
                }

                if startsWith(chars, at: idx, literal: "<!--") {
                    idx = advancePast(chars, from: idx + 4, literal: "-->")
                    continue
                }
                if startsWithCaseInsensitive(chars, at: idx, literal: "<![cdata[") {
                    let start = idx + 9
                    let end = findLiteral(chars, from: start, literal: "]]>")
                    let content = String(String.UnicodeScalarView(chars[start..<(end ?? n)]))
                    if skipStack.isEmpty {
                        out.append(escapeXMLText(content))
                        if !hasNonWhitespaceOutput && content.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) {
                            hasNonWhitespaceOutput = true
                        }
                    }
                    idx = end.map { $0 + 3 } ?? n
                    continue
                }
                if startsWith(chars, at: idx, literal: "<?") {
                    let start = idx + 2
                    let end = findLiteral(chars, from: start, literal: "?>")
                    let piBody = String(String.UnicodeScalarView(chars[start..<(end ?? n)])).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !emittedXMLHeader, !hasNonWhitespaceOutput,
                       piBody.lowercased().hasPrefix("xml ") || piBody.lowercased() == "xml" {
                        out.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
                        emittedXMLHeader = true
                    }
                    idx = end.map { $0 + 2 } ?? n
                    continue
                }
                if idx + 1 < n && chars[idx + 1] == "!" {
                    idx = skipBangDirective(chars, from: idx)
                    continue
                }

                guard let parsed = parseTag(chars, from: idx) else {
                    let next = idx + 1
                    if next < n && (isNameStartChar(chars[next]) || chars[next] == "/") {
                        // Discard malformed markup up to the next tag boundary.
                        idx = next
                        while idx < n && chars[idx] != "<" && chars[idx] != ">" { idx += 1 }
                        if idx < n && chars[idx] == ">" { idx += 1 }
                    } else {
                        if skipStack.isEmpty {
                            out.append("&lt;")
                            hasNonWhitespaceOutput = true
                        }
                        idx += 1
                    }
                    continue
                }
                idx = parsed.nextIndex

                if parsed.isClosing {
                    if !skipStack.isEmpty {
                        let (_, closeLocal) = splitQName(parsed.rawName)
                        let lowerClose = closeLocal.lowercased()
                        if let matchIdx = skipStack.lastIndex(of: lowerClose) {
                            skipStack.removeSubrange(matchIdx...)
                        }
                        continue
                    }
                    if nsStack.count > 1, let openTag = nsStack.last?.canonicalElement {
                        let (_, closeLocal) = splitQName(parsed.rawName)
                        if allowedElements[closeLocal.lowercased()] == openTag {
                            _ = nsStack.popLast()
                            out.append("</\(openTag)>")
                        }
                    }
                    continue
                }

                if !skipStack.isEmpty {
                    let (_, skipLocal) = splitQName(parsed.rawName)
                    let lowerSkip = skipLocal.lowercased()
                    if !parsed.isSelfClosing {
                        if lowerSkip == "script" {
                            idx = advancePastClosingRawTag(chars, from: idx, tagName: "script")
                        } else if !htmlVoidTags.contains(lowerSkip) {
                            skipStack.append(lowerSkip)
                        }
                    }
                    continue
                }

                var frame = nsStack[nsStack.count - 1]
                for (attrName, rawVal) in parsed.attributes {
                    let decoded = decodeEntities(rawVal).trimmingCharacters(in: .whitespacesAndNewlines)
                    let lowerName = attrName.lowercased()
                    if lowerName == "xmlns" {
                        frame.defaultNS = decoded
                    } else if lowerName.hasPrefix("xmlns:") {
                        let pfx = String(lowerName.dropFirst(6))
                        guard frame.prefixes.count < 64 || frame.prefixes[pfx] != nil else { return "" }
                        if !pfx.isEmpty {
                            frame.prefixes[pfx] = decoded
                        }
                    }
                }

                let (elemPrefix, elemLocal) = splitQName(parsed.rawName)
                let resolvedNS: String?
                if let pfx = elemPrefix {
                    resolvedNS = frame.prefixes[pfx.lowercased()]
                } else {
                    resolvedNS = frame.defaultNS.isEmpty ? svgNS : frame.defaultNS
                }

                guard resolvedNS == svgNS,
                      let canonicalTag = allowedElements[elemLocal.lowercased()] else {
                    if !parsed.isSelfClosing {
                        let lowerDisallowed = elemLocal.lowercased()
                        if lowerDisallowed == "script" {
                            idx = advancePastClosingRawTag(chars, from: idx, tagName: "script")
                        } else if !htmlVoidTags.contains(lowerDisallowed) {
                            skipStack.append(lowerDisallowed)
                        }
                    }
                    continue
                }

                // Bound the renderer's work separately from the serialized byte limit.
                remainingElements -= 1
                guard remainingElements >= 0 else { return "" }
                if canonicalTag == "use" || canonicalTag == "filter" {
                    guard !nsStack.contains(where: { $0.canonicalElement == canonicalTag }) else { return "" }
                    if canonicalTag == "use" { remainingUses -= 1 } else { remainingFilters -= 1 }
                    guard remainingUses >= 0, remainingFilters >= 0 else { return "" }
                } else if canonicalTag.hasPrefix("fe") {
                    remainingPrimitives -= 1
                    guard remainingPrimitives >= 0 else { return "" }
                }

                if canonicalTag == "style" {
                    if parsed.isSelfClosing {
                        continue
                    }
                    out.append("<style>")
                    hasNonWhitespaceOutput = true
                    nsStack.append(NamespaceFrame(defaultNS: frame.defaultNS, prefixes: frame.prefixes, canonicalElement: "style", emittedXlinkNS: frame.emittedXlinkNS))
                    insideStyleDepth = 1
                    styleBuffer.removeAll(keepingCapacity: true)
                    continue
                }

                var sanitizedAttrs: [(String, String)] = []
                var seenAttrNames = Set<String>()
                var usesXlink = false

                if canonicalTag == "svg" {
                    sanitizedAttrs.append(("xmlns", svgNS))
                    seenAttrNames.insert("xmlns")
                }

                for (rawAttrName, rawAttrVal) in parsed.attributes {
                    let decodedVal = decodeEntities(rawAttrVal)
                    let lowerFull = rawAttrName.lowercased()
                    if lowerFull == "xmlns" || lowerFull.hasPrefix("xmlns:") {
                        if canonicalTag == "svg" && lowerFull == "xmlns:xlink" && decodedVal.trimmingCharacters(in: .whitespacesAndNewlines) == xlinkNS {
                            usesXlink = true
                        }
                        continue
                    }

                    let (attrPrefix, attrLocal) = splitQName(rawAttrName)
                    let lowerLocal = attrLocal.lowercased()
                    if lowerFull.hasPrefix("on") || lowerLocal.hasPrefix("on") {
                        continue
                    }

                    if lowerLocal == "href" {
                        let pfxLower = attrPrefix?.lowercased()
                        guard pfxLower == nil || (pfxLower == "xlink" && (frame.prefixes["xlink"] ?? xlinkNS) == xlinkNS) else {
                            continue
                        }
                        guard let safeFrag = sanitizeLocalFragment(decodedVal) else { continue }
                        let outAttr = (pfxLower == "xlink") ? "xlink:href" : "href"
                        if pfxLower == "xlink" { usesXlink = true }
                        if seenAttrNames.insert(outAttr).inserted {
                            sanitizedAttrs.append((outAttr, safeFrag))
                        }
                        continue
                    }

                    if let pfx = attrPrefix?.lowercased() {
                        if pfx == "xml" && lowerLocal == "space" {
                            let cleanSpace = decodedVal.trimmingCharacters(in: .whitespacesAndNewlines)
                            if (cleanSpace == "preserve" || cleanSpace == "default"),
                               seenAttrNames.insert("xml:space").inserted {
                                sanitizedAttrs.append(("xml:space", cleanSpace))
                            }
                        }
                        continue
                    }

                    guard let canonicalAttr = allowedAttributes[lowerLocal] else { continue }
                    let finalValue: String
                    if canonicalAttr == "style" {
                        finalValue = sanitizeCSSDeclarations(decodedVal)
                        if finalValue.isEmpty { continue }
                    } else {
                        guard let cleanAttrVal = sanitizeAttributeValue(decodedVal) else { continue }
                        finalValue = cleanAttrVal
                    }
                    if canonicalTag.hasPrefix("fe"), !acceptsFilterParameter(canonicalAttr, finalValue) { return "" }
                    if seenAttrNames.insert(canonicalAttr).inserted {
                        sanitizedAttrs.append((canonicalAttr, finalValue))
                    }
                }

                if usesXlink && canonicalTag == "svg" && seenAttrNames.insert("xmlns:xlink").inserted {
                    sanitizedAttrs.insert(("xmlns:xlink", xlinkNS), at: 1)
                    frame.emittedXlinkNS = true
                } else if usesXlink && !frame.emittedXlinkNS {
                    if seenAttrNames.insert("xmlns:xlink").inserted {
                        sanitizedAttrs.insert(("xmlns:xlink", xlinkNS), at: 0)
                    }
                    frame.emittedXlinkNS = true
                }

                let nodeIndex = nodes.count
                nodes[nsStack.last?.node ?? 0].children.append(nodeIndex)
                var node = RenderNode()
                for (key, value) in sanitizedAttrs {
                    if key == "id", !value.isEmpty, ids[value] == nil { ids[value] = nodeIndex }
                    if canonicalTag == "use", key == "href" || key == "xlink:href" {
                        node.references.append(String(value.dropFirst()))
                    }
                }
                nodes.append(node)
                out.append("<\(canonicalTag)")
                hasNonWhitespaceOutput = true
                for (k, v) in sanitizedAttrs {
                    out.append(" \(k)=\"\(escapeXMLAttribute(v))\"")
                }
                if parsed.isSelfClosing {
                    out.append("/>")
                } else {
                    out.append(">")
                    nsStack.append(NamespaceFrame(
                        defaultNS: frame.defaultNS,
                        prefixes: frame.prefixes,
                        canonicalElement: canonicalTag,
                        emittedXlinkNS: frame.emittedXlinkNS,
                        node: nodeIndex
                    ))
                }
            } else {
                let textStart = idx
                while idx < n && chars[idx] != "<" {
                    idx += 1
                }
                if skipStack.isEmpty {
                    let rawChunk = String(String.UnicodeScalarView(chars[textStart..<idx]))
                    if insideStyleDepth > 0 {
                        styleBuffer.append(decodeEntities(rawChunk))
                    } else {
                        let escaped = escapeXMLText(decodeEntities(rawChunk))
                        out.append(escaped)
                        if !hasNonWhitespaceOutput && escaped.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) {
                            hasNonWhitespaceOutput = true
                        }
                    }
                }
            }
        }

        if insideStyleDepth > 0 {
            let cleanCSS = sanitizeCSSBlock(styleBuffer)
            out.append(escapeXMLText(cleanCSS))
            out.append("</style>")
            if nsStack.count > 1 { _ = nsStack.popLast() }
        }
        while nsStack.count > 1 {
            if let openTag = nsStack.popLast()?.canonicalElement {
                out.append("</\(openTag)>")
            }
        }
        if remainingUses < 256, !withinRenderBudget(nodes, ids: ids) { return "" }
        return out
    }

    private struct ParsedTag {
        let isClosing: Bool
        let isSelfClosing: Bool
        let rawName: String
        let attributes: [(String, String)]
        let nextIndex: Int
    }

    private static func parseTag(_ chars: [UnicodeScalar], from start: Int) -> ParsedTag? {
        let n = chars.count
        var i = start + 1
        guard i < n else { return nil }

        var isClosing = false
        if chars[i] == "/" {
            isClosing = true
            i += 1
        }
        guard i < n, isNameStartChar(chars[i]) else { return nil }
        let nameStart = i
        while i < n && isNameChar(chars[i]) {
            i += 1
        }
        let rawName = String(String.UnicodeScalarView(chars[nameStart..<i]))

        var attrs: [(String, String)] = []
        var isSelfClosing = false

        while i < n {
            let c = chars[i]
            if isXMLWhitespace(c) {
                i += 1
                continue
            }
            if c == "<" {
                return nil
            }
            if c == ">" {
                return ParsedTag(isClosing: isClosing, isSelfClosing: isSelfClosing, rawName: rawName, attributes: attrs, nextIndex: i + 1)
            }
            if c == "/" {
                i += 1
                if i < n && chars[i] == ">" {
                    isSelfClosing = true
                    return ParsedTag(isClosing: isClosing, isSelfClosing: true, rawName: rawName, attributes: attrs, nextIndex: i + 1)
                }
                continue
            }
            if c == "\"" || c == "'" {
                let quote = c
                i += 1
                while i < n && chars[i] != quote && chars[i] != ">" && chars[i] != "<" {
                    i += 1
                }
                if i < n && chars[i] == quote { i += 1 }
                continue
            }
            if !isNameStartChar(c) {
                i += 1
                continue
            }

            let attrStart = i
            while i < n && isNameChar(chars[i]) {
                i += 1
            }
            let attrName = String(String.UnicodeScalarView(chars[attrStart..<i]))
            while i < n && isXMLWhitespace(chars[i]) {
                i += 1
            }
            if i < n && chars[i] == "=" {
                i += 1
                while i < n && isXMLWhitespace(chars[i]) {
                    i += 1
                }
                if i < n && (chars[i] == "\"" || chars[i] == "'") {
                    let quote = chars[i]
                    i += 1
                    let valStart = i
                    while i < n && chars[i] != quote && chars[i] != "<" {
                        i += 1
                    }
                    guard i < n, chars[i] == quote else { return nil }
                    let val = String(String.UnicodeScalarView(chars[valStart..<i]))
                    if i < n && chars[i] == quote { i += 1 }
                    attrs.append((attrName, val))
                } else {
                    let valStart = i
                    while i < n && !isXMLWhitespace(chars[i]) && chars[i] != ">" && chars[i] != "<" {
                        if chars[i] == "/" && i + 1 < n && chars[i + 1] == ">" {
                            break
                        }
                        i += 1
                    }
                    let val = String(String.UnicodeScalarView(chars[valStart..<i]))
                    attrs.append((attrName, val))
                }
            } else {
                attrs.append((attrName, ""))
            }
        }
        return nil
    }

    private static func skipBangDirective(_ chars: [UnicodeScalar], from start: Int) -> Int {
        let n = chars.count
        var i = start + 2
        var bracketDepth = 0
        var activeQuote: UnicodeScalar?
        while i < n {
            let c = chars[i]
            if let q = activeQuote {
                if c == q { activeQuote = nil }
                i += 1
                continue
            }
            if c == "\"" || c == "'" {
                activeQuote = c
            } else if c == "[" {
                bracketDepth += 1
            } else if c == "]" && bracketDepth > 0 {
                bracketDepth -= 1
            } else if c == ">" && bracketDepth == 0 {
                return i + 1
            }
            i += 1
        }
        return n
    }

    private static func sanitizeLocalFragment(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard trimmed.hasPrefix("#"), trimmed.count >= 2 else { return nil }
        for scalar in trimmed.dropFirst().unicodeScalars {
            let v = scalar.value
            let ok = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                || scalar == "_" || scalar == "-" || scalar == "." || scalar == ":"
            if !ok { return nil }
        }
        return trimmed
    }

    private static func sanitizeAttributeValue(_ value: String) -> String? {
        var needsDeepCSSCheck = false
        for byte in value.utf8 {
            if byte == 0x2F || byte == 0x5C || byte == 0x3A || byte == 0x40 || byte == 0x28 {
                needsDeepCSSCheck = true
                break
            }
        }
        guard needsDeepCSSCheck else { return value }
        let unescapedCSS = decodeCSSBackslashEscapes(stripCSSComments(value))
        guard !unescapedCSS.contains("\\"), !unescapedCSS.contains("/*") else { return nil }
        let lower = unescapedCSS.lowercased()
        if lower.contains("javascript:") || lower.contains("vbscript:") || lower.contains("data:") || lower.contains("@import") || lower.contains("expression(") {
            return nil
        }
        return rewriteUnsafeCSSURLs(in: unescapedCSS)
    }

    private static func sanitizeCSSDeclarations(_ raw: String) -> String {
        let cleaned = sanitizeCSSCore(raw)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizeCSSBlock(_ raw: String) -> String {
        let decoded = decodeEntities(raw)
        return sanitizeCSSCore(decoded)
    }

    private static let htmlVoidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img",
        "input", "link", "meta", "param", "source", "track", "wbr"
    ]

    private static func advancePastClosingRawTag(_ chars: [UnicodeScalar], from start: Int, tagName: String) -> Int {
        let n = chars.count
        var i = start
        while i < n {
            if chars[i] == "<", i + 1 < n, chars[i + 1] == "/", let parsed = parseTag(chars, from: i), parsed.isClosing {
                let (_, local) = splitQName(parsed.rawName)
                if local.lowercased() == tagName {
                    return parsed.nextIndex
                }
            }
            i += 1
        }
        return n
    }

    private static func sanitizeCSSCore(_ input: String) -> String {
        let withoutComments = stripCSSComments(input)
        let unescaped = decodeCSSBackslashEscapes(withoutComments)
        // Reject ambiguous output before it can be interpreted as another CSS escape or comment.
        guard !unescaped.contains("\\"), !unescaped.contains("/*") else { return "" }
        let strippedAtRules = stripDangerousAtRules(unescaped)
        let rewrittenURLs = rewriteUnsafeCSSURLs(in: strippedAtRules)
        let lower = rewrittenURLs.lowercased()
        if lower.contains("expression(") || lower.contains("javascript:") || lower.contains("vbscript:") || lower.contains("-moz-binding") || lower.contains("behavior:") {
            return ""
        }
        return rewrittenURLs
    }

    private static func stripCSSComments(_ css: String) -> String {
        let scalars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if i + 1 < scalars.count && scalars[i] == "/" && scalars[i + 1] == "*" {
                i += 2
                while i + 1 < scalars.count && !(scalars[i] == "*" && scalars[i + 1] == "/") {
                    i += 1
                }
                i += 2
            } else {
                out.append(scalars[i])
                i += 1
            }
        }
        return String(out)
    }

    private static func decodeCSSBackslashEscapes(_ css: String) -> String {
        guard css.contains("\\") else { return css }
        let scalars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\" && i + 1 < scalars.count {
                i += 1
                if scalars[i] == "\n" || scalars[i] == "\r" {
                    if scalars[i] == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" {
                        i += 1
                    }
                    i += 1
                    continue
                }
                var hexVal: UInt32 = 0
                var hexDigits = 0
                while i < scalars.count && hexDigits < 6, let digit = hexDigitValue(scalars[i]) {
                    hexVal = (hexVal << 4) | digit
                    hexDigits += 1
                    i += 1
                }
                if hexDigits > 0 {
                    if i < scalars.count && isXMLWhitespace(scalars[i]) {
                        if scalars[i] == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" {
                            i += 1
                        }
                        i += 1
                    }
                    if let decoded = UnicodeScalar(hexVal), decoded.value >= 0x20 {
                        out.append(decoded)
                    }
                } else {
                    if scalars[i] == "\"" || scalars[i] == "'" || scalars[i] == "\\" {
                        out.append("\\")
                    }
                    out.append(scalars[i])
                    i += 1
                }
            } else {
                out.append(scalars[i])
                i += 1
            }
        }
        return String(out)
    }

    private static func stripDangerousAtRules(_ css: String) -> String {
        guard css.contains("@") else { return css }
        let scalars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "@" {
                var j = i + 1
                var keyword = ""
                while j < scalars.count && isASCIIAlphaHyphen(scalars[j]) {
                    keyword.unicodeScalars.append(scalars[j])
                    j += 1
                }
                let lowerKW = keyword.lowercased()
                if lowerKW != "media" && lowerKW != "supports" && lowerKW != "keyframes" && lowerKW != "-webkit-keyframes" {
                    var braceDepth = 0
                    var quote: UnicodeScalar?
                    while j < scalars.count {
                        let c = scalars[j]
                        if let q = quote {
                            if c == q { quote = nil }
                            j += 1
                            continue
                        }
                        if c == "\"" || c == "'" {
                            quote = c
                        } else if c == ";" && braceDepth == 0 {
                            j += 1
                            break
                        } else if c == "{" {
                            braceDepth += 1
                        } else if c == "}" && braceDepth > 0 {
                            braceDepth -= 1
                            if braceDepth == 0 {
                                j += 1
                                break
                            }
                        }
                        j += 1
                    }
                    i = j
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    private static func rewriteUnsafeCSSURLs(in text: String) -> String {
        let origScalars = Array(text.unicodeScalars)
        let lowerScalars = origScalars.map { scalar in
            (65...90).contains(scalar.value) ? UnicodeScalar(scalar.value + 32)! : scalar
        }
        let n = origScalars.count
        var out = String.UnicodeScalarView()
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            if let imgSetLen = matchedImageSetFunctionLength(lowerScalars, at: i) {
                var j = i + imgSetLen
                while j < n && isXMLWhitespace(origScalars[j]) { j += 1 }
                if j < n && origScalars[j] == "(" {
                    var k = j + 1
                    var depth = 1
                    var quote: UnicodeScalar?
                    while k < n && depth > 0 {
                        let c = origScalars[k]
                        if c == "\\" && k + 1 < n {
                            k += 2
                            continue
                        }
                        if let q = quote {
                            if c == q { quote = nil }
                        } else if c == "\"" || c == "'" {
                            quote = c
                        } else if c == "(" {
                            depth += 1
                        } else if c == ")" {
                            depth -= 1
                            if depth == 0 { break }
                        }
                        k += 1
                    }
                    for s in "none".unicodeScalars { out.append(s) }
                    i = min(k + 1, n)
                    continue
                }
            }
            if matchesWordFunction(lowerScalars, at: i, word: "url") {
                var j = i + 3
                while j < n && isXMLWhitespace(origScalars[j]) { j += 1 }
                if j < n && origScalars[j] == "(" {
                    var k = j + 1
                    var quote: UnicodeScalar?
                    while k < n {
                        let c = origScalars[k]
                        if c == "\\" && k + 1 < n {
                            k += 2
                            continue
                        }
                        if let q = quote {
                            if c == q { quote = nil }
                        } else if c == "\"" || c == "'" {
                            quote = c
                        } else if c == ")" {
                            break
                        }
                        k += 1
                    }
                    let rawInner = String(String.UnicodeScalarView(origScalars[(j + 1)..<min(k, n)]))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let unquoted = rawInner.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let safeFrag = sanitizeLocalFragment(unquoted) {
                        for s in "url(\(safeFrag))".unicodeScalars { out.append(s) }
                    } else {
                        for s in "none".unicodeScalars { out.append(s) }
                    }
                    i = min(k + 1, n)
                    continue
                }
            }
            out.append(origScalars[i])
            i += 1
        }
        return String(out)
    }

    private static func matchedImageSetFunctionLength(_ lower: [UnicodeScalar], at index: Int) -> Int? {
        if matchesWordFunction(lower, at: index, word: "-webkit-image-set") {
            return 17
        }
        if matchesWordFunction(lower, at: index, word: "image-set") {
            return 9
        }
        return nil
    }

    private static func matchesWordFunction(_ lower: [UnicodeScalar], at index: Int, word: String) -> Bool {
        if index > 0 {
            let prev = lower[index - 1]
            if isASCIIAlphaHyphen(prev) || (prev.value >= 48 && prev.value <= 57) {
                return false
            }
        }
        return startsWith(lower, at: index, literal: word)
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        var out = String.UnicodeScalarView()
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if scalars[i] == "&" {
                var j = i + 1
                while j < n && j - i <= 16 && scalars[j] != ";" && scalars[j] != "&" && !isXMLWhitespace(scalars[j]) {
                    j += 1
                }
                if j < n && scalars[j] == ";" {
                    let entity = String(String.UnicodeScalarView(scalars[(i + 1)..<j]))
                    if let decoded = resolveEntity(entity) {
                        out.append(decoded)
                        i = j + 1
                        continue
                    }
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    private static func resolveEntity(_ entity: String) -> UnicodeScalar? {
        let lower = entity.lowercased()
        switch lower {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "colon": return ":"
        case "tab": return "\t"
        case "newline": return "\n"
        default:
            if lower.hasPrefix("#x") {
                if let code = UInt32(lower.dropFirst(2), radix: 16), let s = UnicodeScalar(code), code > 0 {
                    return s
                }
            } else if lower.hasPrefix("#") {
                if let code = UInt32(lower.dropFirst(), radix: 10), let s = UnicodeScalar(code), code > 0 {
                    return s
                }
            }
            return nil
        }
    }

    private static func splitQName(_ raw: String) -> (String?, String) {
        if let colon = raw.firstIndex(of: ":") {
            let prefix = String(raw[..<colon])
            let local = String(raw[raw.index(after: colon)...])
            return (prefix.isEmpty ? nil : prefix, local)
        }
        return (nil, raw)
    }

    private static func escapeXMLText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeXMLAttribute(_ s: String) -> String {
        escapeXMLText(s)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func isXMLWhitespace(_ s: UnicodeScalar) -> Bool {
        s == " " || s == "\t" || s == "\n" || s == "\r" || s.value == 0x0C
    }

    private static func isNameStartChar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || s == "_" || s == ":" || v >= 0x80
    }

    private static func isNameChar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return isNameStartChar(s) || (v >= 48 && v <= 57) || s == "-" || s == "."
    }

    private static func isASCIIAlphaHyphen(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || s == "-" || s == "_"
    }

    private static func hexDigitValue(_ s: UnicodeScalar) -> UInt32? {
        let v = s.value
        if v >= 48 && v <= 57 { return v - 48 }
        if v >= 65 && v <= 70 { return v - 55 }
        if v >= 97 && v <= 102 { return v - 87 }
        return nil
    }

    private static func startsWith(_ chars: [UnicodeScalar], at index: Int, literal: String) -> Bool {
        let scalars = literal.unicodeScalars
        var i = index
        for expected in scalars {
            guard i < chars.count, chars[i] == expected else { return false }
            i += 1
        }
        return true
    }

    private static func startsWithCaseInsensitive(_ chars: [UnicodeScalar], at index: Int, literal: String) -> Bool {
        let scalars = literal.unicodeScalars
        var i = index
        for expected in scalars {
            guard i < chars.count else { return false }
            let v = chars[i].value
            let lowerV = (v >= 65 && v <= 90) ? (v + 32) : v
            let ev = expected.value
            let lowerE = (ev >= 65 && ev <= 90) ? (ev + 32) : ev
            if lowerV != lowerE {
                return false
            }
            i += 1
        }
        return true
    }

    private static func findLiteral(_ chars: [UnicodeScalar], from start: Int, literal: String) -> Int? {
        let scalars = literal.unicodeScalars
        guard let first = scalars.first else { return nil }
        let litCount = scalars.count
        guard start + litCount <= chars.count else { return nil }
        let limit = chars.count - litCount
        var i = start
        while i <= limit {
            if chars[i] == first {
                var offset = 1
                var matched = true
                var sIdx = scalars.index(after: scalars.startIndex)
                while sIdx < scalars.endIndex {
                    if chars[i + offset] != scalars[sIdx] {
                        matched = false
                        break
                    }
                    offset += 1
                    sIdx = scalars.index(after: sIdx)
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func advancePast(_ chars: [UnicodeScalar], from start: Int, literal: String) -> Int {
        if let pos = findLiteral(chars, from: start, literal: literal) {
            return pos + literal.unicodeScalars.count
        }
        return chars.count
    }
}
