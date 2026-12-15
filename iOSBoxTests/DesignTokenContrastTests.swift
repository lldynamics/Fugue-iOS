import SwiftUI
import UIKit
import XCTest
@testable import iOSBox

@MainActor
final class DesignTokenContrastTests: XCTestCase {
    func testTextContrastOnPaperAndNightInk() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let palette = Palette(style: style)
            for surface in [DS.Surface.canvas, DS.Surface.grouped, DS.Surface.card,
                            DS.Surface.subtle, DS.Surface.elevated, DS.Surface.drawer] {
                let background = palette.rgb(surface)
                XCTAssertEqual(background.x < 0.5, style == .dark)
                let secondary = palette.rgb(DS.Surface.inkSecondary)
                XCTAssertGreaterThanOrEqual(contrast(secondary, background), 4.5)
                let hint = palette.rgb(DS.Surface.inputHint)
                XCTAssertGreaterThanOrEqual(contrast(hint, background), 4.5)
                XCTAssertLessThan(contrast(hint, background), contrast(secondary, background))
                for theme in DS.AccentTheme.allCases {
                    let text = palette.rgb(theme.readableText)
                    let chip = palette.rgb(theme.softFill, over: background)
                    let context = "\(style.rawValue) \(theme.rawValue) on \(background)"
                    XCTAssertGreaterThanOrEqual(contrast(text, background), 4.5, context)
                    XCTAssertGreaterThanOrEqual(contrast(text, chip), 4.5, context)
                }
            }

            for theme in DS.AccentTheme.allCases {
                let label = palette.rgb(theme.solidForeground)
                let fill = palette.rgb(theme.solidFill)
                XCTAssertGreaterThanOrEqual(contrast(label, fill), 4.5, "\(style.rawValue) \(theme.rawValue)")
            }
        }
    }

    func testCodeContrast() throws {
        let code = """
        let value = 42 // note
        print("rain")
        """
        let sample = SyntaxHighlighter.highlight(code: code, language: "swift", cacheable: true)
        let copy = CodeBlockCard(language: "swift", code: code).copyButton
        for style in [UIUserInterfaceStyle.light, .dark] {
            let palette = Palette(style: style)
            let background = palette.rgb(DS.Surface.subtle)
            func check(_ label: String, _ color: Color, over base: SIMD3<Double>) {
                let ratio = contrast(palette.rgb(color, over: base), base)
                let context = "\(style == .dark ? "dark" : "light") \(label)"
                print("Code contrast \(context) = \(ratio)")
                XCTAssertGreaterThanOrEqual(ratio, 4.5, context)
            }
            for token in ["let", "42", "// note", #""rain""#] {
                let range = try XCTUnwrap(sample.range(of: token))
                check(token, try XCTUnwrap(sample[range].foregroundColor), over: background)
            }
            check("line numbers", CodeBlockCard.lineNumberColor, over: background)
            for copied in [false, true] {
                let chip = copy.chip(copied: copied)
                check(copied ? "copied" : "copy", chip.foreground, over: palette.rgb(chip.fill))
            }
        }
    }

    private struct Palette {
        let traits: UITraitCollection
        init(style: UIUserInterfaceStyle) {
            traits = UITraitCollection(userInterfaceStyle: style)
        }

        func rgb(_ color: Color, over base: SIMD3<Double> = .zero) -> SIMD3<Double> {
            let uiColor = UIColor(color).resolvedColor(with: traits)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
            guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &alpha) else {
                XCTFail("Could not convert \(uiColor) to sRGB")
                return .zero
            }
            let opacity = Double(alpha)
            return SIMD3(Double(r), Double(g), Double(b)) * opacity + base * (1 - opacity)
        }
    }

    private func contrast(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: SIMD3<Double>) -> Double {
            0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
