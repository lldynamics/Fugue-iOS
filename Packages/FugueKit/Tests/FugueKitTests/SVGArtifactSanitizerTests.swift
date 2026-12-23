import Foundation
import Testing
import FugueCore

@Suite("SVG artifact sanitizer")
struct SVGArtifactSanitizerTests {
    @Test func boundsRenderingWork() {
        for (element, limit) in [("use", 256), ("filter", 32), ("feBlend", 256)] {
            let nodes = String(repeating: "<\(element)/>", count: limit)
            #expect(!SVGSafeAllowlistSanitizer.sanitize("<svg>\(nodes)</svg>").isEmpty)
            #expect(SVGSafeAllowlistSanitizer.sanitize("<svg>\(nodes)<\(element)/></svg>").isEmpty)
        }
        #expect(SVGSafeAllowlistSanitizer.sanitize("<svg><filter><filter/></filter></svg>").isEmpty)
    }

    @Test func validatesLocalReferencesAndFilterRanges() {
        let valid = "<svg><use href=\"#shape\"/><g id=\"shape\"><circle r=\"2\"/></g></svg>"
        #expect(!SVGSafeAllowlistSanitizer.sanitize(valid).isEmpty)
        let recursive = "<svg><g id=\"a\"><use href=\"#a\"/></g></svg>"
        #expect(SVGSafeAllowlistSanitizer.sanitize(recursive).isEmpty)
        for (tag, key, accepted, rejected) in [
            ("feGaussianBlur", "stdDeviation", "2 4", "2 65"),
            ("feMorphology", "radius", "1, 2", "-1"),
            ("feTurbulence", "numOctaves", "4", "9"),
            ("feConvolveMatrix", "order", "3", "16"),
            ("feDisplacementMap", "scale", "-12", "NaN")
        ] {
            func clean(_ value: String) -> String {
                SVGSafeAllowlistSanitizer.sanitize("<svg><filter><\(tag) \(key)=\"\(value)\"/></filter></svg>")
            }
            #expect(!clean(accepted).isEmpty)
            #expect(clean(rejected).isEmpty)
        }
    }

    @Test func preservesNamespacedSiblingReferences() {
        let source = #"""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><defs><circle id="marker" r="5"/></defs><g><use xlink:href="#marker"/></g><g><use xlink:href="#marker"/></g></svg>
        """#
        let result = SVGSafeAllowlistSanitizer.sanitize(source)
        #expect(result.components(separatedBy: ##"xlink:href="#marker""##).count == 3)
        #expect(XMLParser(data: Data(result.utf8)).parse())
    }

    @Test func keepsLocalPaintAndBoundsOversizedInput() {
        let source = "<svg><rect width=\"2\" height=\"3\" stroke=\"url(#paint)\"/></svg>"
        let result = SVGSafeAllowlistSanitizer.sanitize(source)
        #expect(result.contains("url(#paint)"))
        #expect(XMLParser(data: Data(result.utf8)).parse())
        let limit = 2 * 1024 * 1024
        let oversized = "<!--" + String(repeating: "x", count: limit) + "-->\(source)"
        #expect(SVGSafeAllowlistSanitizer.sanitize(oversized).isEmpty)
    }
}
