import CoreGraphics
import SwiftUI
import Synchronization
import SwiftMath
import UIKit

/// Off-`@MainActor` CoreGraphics math typesetter and thread-safe bitmap cache powered by
/// SwiftMath's `MTMathListBuilder` and `MTMathImage`, keeping layout/rasterization off the main thread.
enum MathRenderer {
    struct Rendered: @unchecked Sendable {
        let image: UIImage
        /// Distance from the math baseline to the image bottom; used to align inline math
        /// with the surrounding text baseline.
        let descent: CGFloat
    }

    private struct CacheEntry: @unchecked Sendable {
        let rendered: Rendered?
        let costBytes: Int
    }

    private final class CacheStore: Sendable {
        private struct State {
            var entries: [String: CacheEntry] = [:]
            var order: [String] = []
            var totalBytes: Int = 0
        }

        private let state = Mutex(State())
        private let maxCount = 400
        private let maxBytes = 24 * 1024 * 1024

        func value(forKey key: String) -> Rendered?? {
            state.withLock { store in
                guard let hit = store.entries[key] else { return nil }
                if let idx = store.order.firstIndex(of: key) {
                    store.order.remove(at: idx)
                    store.order.append(key)
                }
                return .some(hit.rendered)
            }
        }

        func insert(_ rendered: Rendered?, costBytes: Int, forKey key: String) {
            state.withLock { store in
                if let existing = store.entries.removeValue(forKey: key) {
                    store.totalBytes = max(0, store.totalBytes - existing.costBytes)
                    store.order.removeAll { $0 == key }
                }
                store.entries[key] = CacheEntry(rendered: rendered, costBytes: costBytes)
                store.order.append(key)
                store.totalBytes += costBytes
                while (store.entries.count > maxCount || store.totalBytes > maxBytes),
                      let oldest = store.order.first {
                    store.order.removeFirst()
                    if let removed = store.entries.removeValue(forKey: oldest) {
                        store.totalBytes = max(0, store.totalBytes - removed.costBytes)
                    }
                }
            }
        }
    }

    static let maximumInputCharacters = InlineMathParser.maximumInputCharacters
    private static let maximumCanvasWidth: CGFloat = 4_096
    private static let maximumCanvasHeight: CGFloat = 2_048
    private static let maximumCanvasArea: CGFloat = 2_000_000
    private static let cache = CacheStore()
    private static let fontManagerMutex = Mutex<MTFontManager>(MTFontManager())
    private static let sharedColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Prewarms any `$...$` / `$$...$$` / `\(...\)` formulas inside newly closed markdown blocks on
    /// a background utility task without touching the main actor.
    static func prewarmAsync(
        in markdownSegment: String,
        fontSize: CGFloat = 17,
        displayFontSize: CGFloat? = nil,
        colorScheme: ColorScheme = .light
    ) {
        let segments = InlineMathParser.split(markdownSegment)
        let mathParts: [(String, Bool)] = segments.compactMap { segment in
            guard case .math(let tex, let display) = segment else { return nil }
            return (tex, display)
        }
        guard !mathParts.isEmpty else { return }
        let blockSize = displayFontSize ?? max(15, fontSize * 1.12)
        Task.detached(priority: .utility) {
            for (tex, display) in mathParts {
                if Task.isCancelled { return }
                let size = display ? blockSize : fontSize
                _ = render(latex: tex, fontSize: size, colorScheme: colorScheme, displayStyle: display)
            }
        }
    }

    private static func cacheKey(
        trimmed: String,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        displayStyle: Bool,
        displayScale: CGFloat
    ) -> String {
        let safeScale = max(1.0, min(displayScale, 3.0))
        let roundedSize = (fontSize * 2).rounded() / 2
        let isDark = colorScheme == .dark
        return "\(displayStyle ? "D" : "T")|\(roundedSize)|\(safeScale)|\(isDark ? "dark" : "light")|\(trimmed)"
    }

    /// Synchronous lock-protected cache lookup that never rasterizes on the calling thread.
    /// Returns `nil` on cache miss, `.some(nil)` when previously cached as invalid, or `.some(rendered)` on hit.
    static func cached(
        latex: String,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        displayStyle: Bool,
        displayScale: CGFloat = 3.0
    ) -> Rendered?? {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumInputCharacters else { return .some(nil) }
        let key = cacheKey(
            trimmed: trimmed,
            fontSize: fontSize,
            colorScheme: colorScheme,
            displayStyle: displayStyle,
            displayScale: displayScale
        )
        return cache.value(forKey: key)
    }

    /// Renders a formula off the main actor, returning immediately on cache hit.
    static func renderAsync(
        latex: String,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        displayStyle: Bool,
        displayScale: CGFloat = 3.0
    ) async -> Rendered? {
        if let hit = cached(
            latex: latex,
            fontSize: fontSize,
            colorScheme: colorScheme,
            displayStyle: displayStyle,
            displayScale: displayScale
        ) {
            return hit
        }
        return await Task.detached(priority: .userInitiated) {
            render(
                latex: latex,
                fontSize: fontSize,
                colorScheme: colorScheme,
                displayStyle: displayStyle,
                displayScale: displayScale
            )
        }.value
    }

    /// Thread-safe, pure CoreGraphics math rendering. Returns nil if parsing fails or dimensions exceed limits.
    static func render(
        latex: String,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        displayStyle: Bool,
        displayScale: CGFloat = 3.0
    ) -> Rendered? {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumInputCharacters else { return nil }

        let safeScale = max(1.0, min(displayScale, 3.0))
        let roundedSize = (fontSize * 2).rounded() / 2
        let isDark = colorScheme == .dark
        let key = cacheKey(
            trimmed: trimmed,
            fontSize: roundedSize,
            colorScheme: colorScheme,
            displayStyle: displayStyle,
            displayScale: safeScale
        )
        if let hit = cache.value(forKey: key) {
            return hit
        }

        let font = fontManagerMutex.withLock { manager -> MTFont? in
            manager.latinModernFont(withSize: roundedSize)
        }
        guard let font else {
            cache.insert(nil, costBytes: 64, forKey: key)
            return nil
        }

        var error: NSError?
        guard MTMathListBuilder.build(fromString: trimmed, error: &error) != nil, error == nil else {
            cache.insert(nil, costBytes: 64, forKey: key)
            return nil
        }

        let textColor = isDark
            ? UIColor.label.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
            : UIColor.label.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let mathImage = MTMathImage(
            latex: trimmed,
            fontSize: fontSize,
            textColor: textColor,
            labelMode: displayStyle ? .display : .text,
            textAlignment: .left
        )
        mathImage.font = font
        let (renderError, uiImage) = mathImage.asImage()
        guard renderError == nil, let image = uiImage else {
            cache.insert(nil, costBytes: 64, forKey: key)
            return nil
        }

        let size = image.size
        var rendered: Rendered?
        var byteCost = 64

        if size.width > 0, size.height > 0,
           size.width.isFinite, size.height.isFinite,
           size.width <= maximumCanvasWidth,
           size.height <= maximumCanvasHeight,
           size.width * size.height <= maximumCanvasArea {
            let pixelWidth = max(1, Int(ceil(size.width * image.scale)))
            let pixelHeight = max(1, Int(ceil(size.height * image.scale)))
            let estimatedDescent = max(0, size.height / 2.0 - fontSize * 0.25)
            rendered = Rendered(image: image, descent: estimatedDescent)
            byteCost = max(64, pixelWidth * pixelHeight * 4)
        }

        cache.insert(rendered, costBytes: byteCost, forKey: key)
        return rendered
    }
}
