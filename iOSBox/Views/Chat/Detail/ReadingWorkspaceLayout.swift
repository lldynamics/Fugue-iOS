import SwiftUI
import FugueLLM

private enum Pane: Hashable { case primary, secondary }

private struct PaneBounds: PreferenceKey {
    static var defaultValue: [Pane: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Pane: Anchor<CGRect>], nextValue: () -> [Pane: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

enum ReadingSplitSeparator: Equatable {
    case none
    case interactiveHorizontal(x: CGFloat)
    case staticHorizontal(x: CGFloat)
    case staticVertical(y: CGFloat)
}

extension EnvironmentValues {
    @Entry var readingPanesStacked: Bool? = nil
}

struct ReadingSplitGeometry: Equatable {
    static let dividerWidth: CGFloat = 14

    let first: CGRect
    let second: CGRect
    let separator: ReadingSplitSeparator

    // Use the measured panes, including arrangements with a physical gap.
    var stacked: Bool { first.maxY <= second.minY || second.maxY <= first.minY }

    static func bookFraction(width: CGFloat, isPad: Bool, saved: Double?) -> Double {
        if let saved { return saved }
        guard isPad else { return 0.56 }
        // Split smaller windows evenly. Once chat has 540 pt, give extra room
        // to the book until it reaches the original wide-window proportion.
        let usable = max(1, width - dividerWidth)
        return min(0.56, max(0.5, 1 - 540 / usable))
    }

    static func preferredBookFraction(height: CGFloat) -> Double {
        // Leave more room for the transcript when the keyboard shortens a stacked workspace.
        min(0.5, max(0.36, 1 - 340 / max(1, Double(height))))
    }

    static func resolve(
        bounds: CGRect,
        fraction: Double,
        showBook: Bool,
        showChat: Bool,
        layoutDirection: LayoutDirection = .leftToRight,
        measuredPrimary: CGRect? = nil,
        measuredSecondary: CGRect? = nil,
        hasVerticalDivision: Bool = false
    ) -> ReadingSplitGeometry {
        guard showBook && showChat else {
            return ReadingSplitGeometry(first: bounds, second: bounds, separator: .none)
        }

        let usable = max(0, bounds.width - dividerWidth)
        let minFallbackPane = min(280, usable / 2)
        let primaryWidth = min(max(minFallbackPane, usable * fraction), max(0, usable - minFallbackPane))
        let secondaryWidth = max(0, usable - primaryWidth)

        let leading: CGRect
        let trailing: CGRect
        if layoutDirection == .rightToLeft {
            leading = CGRect(x: bounds.width - primaryWidth, y: 0, width: primaryWidth, height: bounds.height)
            trailing = CGRect(x: 0, y: 0, width: secondaryWidth, height: bounds.height)
        } else {
            leading = CGRect(x: 0, y: 0, width: primaryWidth, height: bounds.height)
            trailing = CGRect(x: primaryWidth + dividerWidth, y: 0, width: secondaryWidth, height: bounds.height)
        }

        if let rawPrimary = measuredPrimary, let rawSecondary = measuredSecondary {
            // ArrangementView may report screen-sized regions while the keyboard has already
            // shortened this stage. Intersect with current bounds and verify both dimensions.
            let primary = rawPrimary.intersection(bounds)
            let secondary = rawSecondary.intersection(bounds)
            let isHorizontal = abs(primary.midY - secondary.midY) < 1
            let minWidth = isHorizontal ? min(220, bounds.width * 0.35) : min(200, bounds.width * 0.5)
            let fits = !primary.isNull && !secondary.isNull
                && primary.width >= minWidth && secondary.width >= minWidth
                && primary.height >= 80 && secondary.height >= 120

            if fits {
                if isHorizontal {
                    let leftPane = primary.minX <= secondary.minX ? primary : secondary
                    let rightPane = primary.minX <= secondary.minX ? secondary : primary
                    let gap = rightPane.minX - leftPane.maxX
                    let midX = (leftPane.maxX + rightPane.minX) / 2
                    if hasVerticalDivision || gap > 2 {
                        let separator: ReadingSplitSeparator = gap < 2 ? .staticHorizontal(x: midX) : .none
                        return ReadingSplitGeometry(first: primary, second: secondary, separator: separator)
                    }
                    // Reserve the 14pt handle channel when ArrangementView lays panes flush on flat displays.
                    let half = dividerWidth / 2
                    let primaryIsLeft = primary.minX <= secondary.minX
                    let insetPrimary = CGRect(
                        x: primaryIsLeft ? primary.minX : primary.minX + half,
                        y: primary.minY,
                        width: max(0, primary.width - half),
                        height: primary.height
                    )
                    let insetSecondary = CGRect(
                        x: primaryIsLeft ? secondary.minX + half : secondary.minX,
                        y: secondary.minY,
                        width: max(0, secondary.width - half),
                        height: secondary.height
                    )
                    return ReadingSplitGeometry(
                        first: insetPrimary,
                        second: insetSecondary,
                        separator: .interactiveHorizontal(x: midX)
                    )
                } else {
                    let topPane = primary.minY <= secondary.minY ? primary : secondary
                    let bottomPane = primary.minY <= secondary.minY ? secondary : primary
                    let gap = bottomPane.minY - topPane.maxY
                    let separator: ReadingSplitSeparator = gap < 2
                        ? .staticVertical(y: (topPane.maxY + bottomPane.minY) / 2)
                        : .none
                    return ReadingSplitGeometry(first: primary, second: secondary, separator: separator)
                }
            }
        }

        let midX = layoutDirection == .rightToLeft
            ? (trailing.maxX + leading.minX) / 2
            : (leading.maxX + trailing.minX) / 2
        return ReadingSplitGeometry(
            first: leading,
            second: trailing,
            separator: .interactiveHorizontal(x: midX)
        )
    }
}

/// The system positions the panes. Their contents keep the same SwiftUI identity across transitions.
struct ReadingWorkspaceLayout<Book: View, Chat: View, DividerView: View>: View {
    let fraction: Double
    let showBook: Bool
    let showChat: Bool
    @ViewBuilder var book: () -> Book
    @ViewBuilder var chat: () -> Chat
    @ViewBuilder var divider: () -> DividerView

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var frames: [Pane: CGRect] = [:]

    var body: some View {
        let isSplit = showBook && showChat
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            let hasVerticalDivision: Bool = {
                guard #available(iOS 27.1, *), isSplit else { return false }
                return proxy.reservedRegions(kind: .division).contains { region in
                    let rect = region.frame.intersection(bounds)
                    return !rect.isNull && rect.height > rect.width && rect.minX > 0 && rect.maxX < bounds.width
                }
            }()
            let layout = ReadingSplitGeometry.resolve(
                bounds: bounds,
                fraction: fraction,
                showBook: showBook,
                showChat: showChat,
                layoutDirection: layoutDirection,
                measuredPrimary: isSplit ? frames[.primary] : nil,
                measuredSecondary: isSplit ? frames[.secondary] : nil,
                hasVerticalDivision: hasVerticalDivision
            )
            let hasBounds = bounds.width > 0 && bounds.height > 0

            ZStack {
                if showBook {
                    book()
                        .frame(
                            width: isSplit && hasBounds ? layout.first.width : nil,
                            height: isSplit && hasBounds ? layout.first.height : nil
                        )
                        .clipped()
                        .position(
                            x: hasBounds ? layout.first.midX : bounds.midX,
                            y: hasBounds ? layout.first.midY : bounds.midY
                        )
                }
                if showChat {
                    chat()
                        .frame(
                            width: isSplit && hasBounds ? layout.second.width : nil,
                            height: isSplit && hasBounds ? layout.second.height : nil
                        )
                        .clipped()
                        .position(
                            x: hasBounds ? layout.second.midX : bounds.midX,
                            y: hasBounds ? layout.second.midY : bounds.midY
                        )
                }
                switch layout.separator {
                case .none:
                    EmptyView()
                case .interactiveHorizontal(let x):
                    divider()
                        .frame(height: bounds.height)
                        .position(x: x, y: bounds.midY)
                case .staticHorizontal(let x):
                    Divider()
                        .frame(height: bounds.height)
                        .position(x: x, y: bounds.midY)
                        .allowsHitTesting(false)
                case .staticVertical(let y):
                    Divider()
                        .frame(width: bounds.width)
                        .position(x: bounds.midX, y: y)
                        .allowsHitTesting(false)
                }
            }
            .environment(\.readingPanesStacked, isSplit && hasBounds ? layout.stacked : nil)
            .frame(width: bounds.width, height: bounds.height)
            .background {
                if #available(iOS 27.1, *), isSplit {
                    ArrangementView {
                        pane(.primary)
                            .splitArrangementLayoutRatio(idealHorizontal: fraction, idealVertical: ReadingSplitGeometry.preferredBookFraction(height: bounds.height))
                    } secondary: {
                        pane(.secondary)
                    }
                    .arrangementViewStyle(.split)
                    .overlayPreferenceValue(PaneBounds.self) { anchors in
                        let rects = anchors.mapValues { proxy[$0] }
                        Color.clear.onChange(of: rects, initial: true) { frames = rects }
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: isSplit) { _, active in
                if !active { frames = [:] }
            }
        }
    }

    private func pane(_ pane: Pane) -> some View {
        Color.clear.anchorPreference(key: PaneBounds.self, value: .bounds) { [pane: $0] }
    }
}

/// Keeps transcript and controls identity stable across fold/unfold transitions so scrolling
/// and active call transports are preserved.
struct CallWorkspaceLayout<Transcript: View, Controls: View>: View {
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @ViewBuilder var transcript: () -> Transcript
    @ViewBuilder var controls: () -> Controls

    @State private var frames: [Pane: CGRect] = [:]
    @State private var naturalControlsHeight: CGFloat = 0

    private var usesAdaptiveSplit: Bool {
        if #available(iOS 27.1, *) {
            return widthClass == .regular && heightClass == .regular
        }
        return false
    }

    var body: some View {
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            let hasBounds = bounds.width > 0 && bounds.height > 0
            let measured: (first: CGRect, second: CGRect, isHorizontal: Bool, gap: CGFloat)? = {
                guard usesAdaptiveSplit,
                      let rawPrimary = frames[.primary],
                      let rawSecondary = frames[.secondary] else { return nil }
                let primary = rawPrimary.intersection(bounds)
                let secondary = rawSecondary.intersection(bounds)
                let isHorizontal = abs(primary.midY - secondary.midY) < 1
                let minW: CGFloat = isHorizontal ? 240 : 200
                guard !primary.isNull, !secondary.isNull,
                      primary.width >= minW, secondary.width >= minW,
                      primary.height >= 100, secondary.height >= 120 else { return nil }
                let gap: CGFloat = isHorizontal
                    ? max(secondary.minX - primary.maxX, primary.minX - secondary.maxX)
                    : max(secondary.minY - primary.maxY, primary.minY - secondary.maxY)
                return (primary, secondary, isHorizontal, gap)
            }()

            let estimatedControlsHeight = naturalControlsHeight > 0
                ? naturalControlsHeight
                : min(140, bounds.height * 0.35)
            let fallbackControlsHeight = min(
                max(estimatedControlsHeight, 0),
                bounds.height * 0.55
            )
            let first = measured?.first ?? CGRect(
                x: 0,
                y: 0,
                width: bounds.width,
                height: max(0, bounds.height - fallbackControlsHeight)
            )
            let second = measured?.second ?? CGRect(
                x: 0,
                y: max(0, bounds.height - fallbackControlsHeight),
                width: bounds.width,
                height: fallbackControlsHeight
            )
            let isSplit = measured != nil

            ZStack {
                transcript()
                    .frame(
                        width: hasBounds ? first.width : nil,
                        height: hasBounds ? first.height : nil
                    )
                    .clipped()
                    .position(
                        x: hasBounds ? first.midX : bounds.midX,
                        y: hasBounds ? first.midY : bounds.midY
                    )

                ScrollView {
                    controls()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 0, abs(height - naturalControlsHeight) > 0.5 {
                                naturalControlsHeight = height
                            }
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(isSplit ? .center : .bottom, for: .alignment)
                .frame(
                    width: hasBounds ? second.width : nil,
                    height: hasBounds ? (second.height > 0 ? second.height : nil) : nil
                )
                .clipped()
                .position(
                    x: hasBounds ? second.midX : bounds.midX,
                    y: hasBounds ? second.midY : bounds.midY
                )

                if let measured, measured.gap < 2 {
                    if measured.isHorizontal {
                        let left = measured.first.minX <= measured.second.minX ? measured.first : measured.second
                        let right = measured.first.minX <= measured.second.minX ? measured.second : measured.first
                        Divider()
                            .frame(height: bounds.height)
                            .position(x: (left.maxX + right.minX) / 2, y: bounds.midY)
                            .allowsHitTesting(false)
                    } else {
                        let top = measured.first.minY <= measured.second.minY ? measured.first : measured.second
                        let bottom = measured.first.minY <= measured.second.minY ? measured.second : measured.first
                        Divider()
                            .frame(width: bounds.width)
                            .position(x: bounds.midX, y: (top.maxY + bottom.minY) / 2)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(width: bounds.width, height: bounds.height)
            .background {
                if #available(iOS 27.1, *), usesAdaptiveSplit {
                    ArrangementView {
                        pane(.primary)
                    } secondary: {
                        pane(.secondary)
                            .splitArrangementLayoutSize(minWidth: 280, idealWidth: 340, maxWidth: 420)
                    }
                    .arrangementViewStyle(.split)
                    .overlayPreferenceValue(PaneBounds.self) { anchors in
                        let rects = anchors.mapValues { proxy[$0] }
                        Color.clear.onChange(of: rects, initial: true) { frames = rects }
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: usesAdaptiveSplit) { _, active in
                if !active { frames = [:] }
            }
        }
    }

    private func pane(_ pane: Pane) -> some View {
        Color.clear.anchorPreference(key: PaneBounds.self, value: .bounds) { [pane: $0] }
    }
}

struct ControlOcclusionRegion: Equatable {
    let frame: CGRect
    let margins: EdgeInsets
}

enum ControlOcclusionLayout {
    static func horizontalInsets(bounds: CGRect, regions: [ControlOcclusionRegion]) -> EdgeInsets {
        guard bounds.width > 0, bounds.height > 0 else { return EdgeInsets() }
        var padding = EdgeInsets()
        let edgeBand = bounds.width * 0.25
        let maxSingleEdgeInset = bounds.width * 0.4
        for region in regions {
            let expanded = CGRect(
                x: region.frame.minX - region.margins.leading,
                y: region.frame.minY - region.margins.top,
                width: region.frame.width + region.margins.leading + region.margins.trailing,
                height: region.frame.height + region.margins.top + region.margins.bottom
            )
            let rect = expanded.intersection(bounds)
            guard !rect.isNull, !rect.isEmpty else { continue }
            if rect.minX <= edgeBand && rect.maxX < bounds.midX {
                padding.leading = max(padding.leading, min(rect.maxX, maxSingleEdgeInset))
            } else if rect.maxX >= bounds.width - edgeBand && rect.minX > bounds.midX {
                padding.trailing = max(padding.trailing, min(bounds.maxX - rect.minX, maxSingleEdgeInset))
            }
        }
        return padding
    }
}

extension View {
    func avoidsControlOcclusion() -> some View { modifier(ControlOcclusionInsets()) }
}

private struct ControlOcclusionInsets: ViewModifier {
    @State private var insets = EdgeInsets()

    func body(content: Content) -> some View {
        content
            .padding(insets)
            .background {
                Color.clear
                    .onGeometryChange(for: EdgeInsets.self) { geometry in
                        guard #available(iOS 27.1, *) else { return EdgeInsets() }
                        let bounds = CGRect(origin: .zero, size: geometry.size)
                        let regions = geometry.reservedRegions(kind: .occlusion).map {
                            ControlOcclusionRegion(frame: $0.frame, margins: $0.margins)
                        }
                        return ControlOcclusionLayout.horizontalInsets(bounds: bounds, regions: regions)
                    } action: { insets = $0 }
            }
    }
}
