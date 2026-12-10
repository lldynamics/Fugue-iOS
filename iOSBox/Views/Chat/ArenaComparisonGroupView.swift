import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var arenaReasoningExpanded: Bool? = nil
    @Entry var arenaReasoningSelection: Binding<Bool>? = nil
}

struct ArenaComparisonGroupView: View {
    let groupID: UUID
    @SceneStorage var selectedTabID: String?
    let messages: [ChatMessage]
    let isGenerating: Bool
    let searchFocus: MessageSearchFocus?
    let onFollowUp: @MainActor (ChatMessage) -> Void
    let onRegenerateSingle: @MainActor (ChatMessage) -> Void
    let onContinueSingle: (@MainActor (ChatMessage) -> Void)?
    let onSelectRevision: (@MainActor (ChatMessage, Int) -> Void)?
    let onQuote: (@MainActor (String) -> Void)?
    let onToggleBookmark: (@MainActor (ChatMessage) -> Void)?
    let onForkConversation: (@MainActor (ChatMessage) -> Void)?
    let onSynthesize: @MainActor () -> Void
    var availableCompareTargets: [ResolvedModelTarget] = []
    var onOpenCitation: (@MainActor (ReadingCitation) -> Void)? = nil
    var onToggleSpeak: (@MainActor (ChatMessage) -> Void)? = nil
    var onRegenerateWithOverride: (@MainActor (ChatMessage, ResolvedModelTarget) -> Void)? = nil
    var onDeleteMessage: (@MainActor (ChatMessage) -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var decision: ArenaDecision?
    @State private var sideBySideOverride: Bool?
    @State private var syncedReasoningExpanded: Bool? = nil
    @State private var preferences = AppPreferences.shared
    @State private var gridMetrics = ComparisonGridMetrics()
    private var availableWidth: CGFloat { gridMetrics.width }

    private var currentActiveMessage: ChatMessage? {
        if let selectedTabID, let found = messages.first(where: { $0.id.uuidString == selectedTabID }) {
            return found
        }
        return messages.first(where: \.isSelectedInGroup) ?? messages.first
    }

    private func displayName(for msg: ChatMessage) -> String {
        if msg.isSynthesis {
            return String(localized: "汇总 · \(msg.modelDisplayName)")
        }
        return msg.modelDisplayName
    }

    private var fitsComparisonGrid: Bool {
        horizontalSizeClass == .regular && availableWidth >= 560
    }

    private var sideBySideLayout: Bool {
        sideBySideOverride ?? (fitsComparisonGrid && searchFocus == nil)
    }

    private func toggleSyncedReasoning() {
        DS.Motion.withAccessibleAnimation(.snappy(duration: 0.25)) {
            let current = syncedReasoningExpanded ?? !preferences.autoCollapseReasoning
            syncedReasoningExpanded = !current
        }
    }

    private func headerChipButton(systemImage: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) { Image(systemName: systemImage); Text(title) }
                .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.sm).padding(.vertical, DS.Spacing.xxs)
                .background(DS.Surface.neutralChipFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    var body: some View {
        let completeCount = ArenaSynthesis.eligibleSources(in: messages, groupID: groupID).count
        let completedReasoningCount = messages.filter { !$0.reasoningContent.isEmpty && !$0.isStreaming }.count
        let effectiveReasoningExpanded = syncedReasoningExpanded ?? !preferences.autoCollapseReasoning
        let theme = preferences.accentTheme

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            // Compact Header Row
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "square.split.2x1.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.readableText)
                    .accessibilityHidden(true)
                Text("多模型并发对比 (\(messages.filter { !$0.isSynthesis }.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if sideBySideLayout && completedReasoningCount >= 2 {
                    headerChipButton(
                        systemImage: effectiveReasoningExpanded ? "chevron.up.circle" : "chevron.down.circle",
                        title: effectiveReasoningExpanded ? String(localized: "收起全部思考") : String(localized: "展开全部思考"),
                        action: toggleSyncedReasoning
                    )
                }

                headerChipButton(
                    systemImage: sideBySideLayout ? "rectangle.stack" : "rectangle.split.2x1",
                    title: sideBySideLayout
                        ? String(localized: "标签视图")
                        : (fitsComparisonGrid ? String(localized: "并排对比") : String(localized: "并排横滑"))
                ) {
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.25)) { sideBySideOverride = !sideBySideLayout }
                }
            }

            // Answer-First Content Stage
            if sideBySideLayout {
                if fitsComparisonGrid {
                    let maxCols: Int = availableWidth >= 1000 ? 4 : (availableWidth >= 840 ? 3 : 2)
                    let gridSpacing = (maxCols == 4 && messages.count >= 4) ? DS.Spacing.sm : DS.Spacing.md
                    let minColWidth: CGFloat = maxCols == 4 ? 240 : 272
                    let colCount = max(1, min(messages.count, maxCols, Int((availableWidth + gridSpacing) / (minColWidth + gridSpacing))))
                    let cols = gridMetrics.columns(count: colCount, spacing: gridSpacing)
                    LazyVGrid(columns: cols, alignment: .leading, spacing: gridSpacing) {
                        ForEach(messages) { msg in
                            singleModelCard(msg, compactPadding: cols.count >= 4)
                        }
                    }
                } else {
                    let cardWidth = max(240, min((availableWidth > 0 ? availableWidth : 360) - 28, 360))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: DS.Spacing.md) {
                            ForEach(messages) { msg in
                                singleModelCard(msg)
                                    .frame(width: cardWidth)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                }
            } else {
                let active = currentActiveMessage
                // Sleek model tab strip directly above the answer card
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DS.Spacing.xs) {
                        ForEach(messages) { msg in
                            let isSelectedTab = (active?.id == msg.id)
                            Button {
                                DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.18)) {
                                    selectedTabID = msg.id.uuidString
                                }
                            } label: {
                                HStack(spacing: DS.Spacing.xs) {
                                    Circle()
                                        .fill(Color(hex: msg.accentHex))
                                        .frame(width: 7, height: 7)

                                    Text(displayName(for: msg))
                                        .font(.caption.weight(isSelectedTab ? .semibold : .regular))
                                        .foregroundStyle(isSelectedTab ? .primary : .secondary)
                                        .lineLimit(1)

                                    if msg.isStreaming {
                                        ProgressView()
                                            .controlSize(.mini)
                                    } else if msg.errorMessage != nil {
                                        Image(systemName: "exclamationmark.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(DS.StatusText.warning)
                                    } else if msg.isSelectedInGroup {
                                        Image(systemName: "checkmark.seal.fill")
                                            .font(.caption2)
                                            .foregroundStyle(theme.readableText)
                                    }
                                }
                                .padding(.horizontal, DS.Spacing.md)
                                .padding(.vertical, 7)
                                .background(
                                    isSelectedTab ? DS.Surface.canvas : DS.Surface.neutralChipFill,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        isSelectedTab ? theme.tintColor.opacity(0.45) : Color.clear,
                                        lineWidth: 1
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelectedTab ? .isSelected : [])
                            .hoverEffect(.highlight)
                        }
                    }
                }

                if let active {
                    singleModelCard(active)
                }
            }

            // Bottom Group Synthesis Bar (placed cleanly after reading)
            HStack(spacing: DS.Spacing.sm) {
                Button(action: onSynthesize) {
                    Label("汇总", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isGenerating || completeCount < 2)

                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            if completeCount < 2 {
                Text("至少需要两条完整答案才能汇总。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: ComparisonGridMetrics.self) { ComparisonGridMetrics($0) } action: { gridMetrics = $0 }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.subtle.opacity(0.7), padding: DS.Spacing.md)
        .sheet(item: $decision) { entry in
            if let message = messages.first(where: { $0.id == entry.selectedID }) {
                ArenaDecisionEditor(entry: entry, message: message)
            }
        }
        .onChange(of: fitsComparisonGrid) {
            sideBySideOverride = nil
        }
        .onChange(of: searchFocus, initial: true) { _, focus in
            guard let focus, focus.groupID == groupID else { return }
            sideBySideOverride = nil
            selectedTabID = focus.messageID.uuidString
        }
        .onChange(of: messages.count) { _, _ in
            if let summary = messages.last(where: \.isSynthesis) { selectedTabID = summary.id.uuidString }
        }
    }

    private func cardActions(for msg: ChatMessage) -> MessageRowActions {
        var actions = MessageRowActions()
        actions.onOpenCitation = onOpenCitation
        if let onToggleSpeak { actions.onToggleSpeak = { onToggleSpeak(msg) } }
        if let onSelectRevision { actions.onSelectRevision = { idx in onSelectRevision(msg, idx) } }
        actions.onRegenerate = { if msg.isSynthesis { onSynthesize() } else { onRegenerateSingle(msg) } }
        if let onRegenerateWithOverride, !msg.isSynthesis {
            actions.onRegenerateWithOverride = { target in onRegenerateWithOverride(msg, target) }
        }
        if let onContinueSingle { actions.onContinueGeneration = { onContinueSingle(msg) } }
        actions.onQuote = onQuote
        if let onToggleBookmark { actions.onToggleBookmark = { onToggleBookmark(msg) } }
        if let onForkConversation { actions.onForkConversation = { onForkConversation(msg) } }
        if let onDeleteMessage { actions.onDeleteMessage = { onDeleteMessage(msg) } }
        return actions
    }

    private func singleModelCard(_ msg: ChatMessage, compactPadding: Bool = false) -> some View {
        let theme = preferences.accentTheme
        let isOutdatedSynthesis = msg.isSynthesis && !ArenaSynthesis.isCurrent(msg, in: messages)

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            // Identity header
            HStack(spacing: DS.Spacing.xs) {
                Circle()
                    .fill(Color(hex: msg.accentHex))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(msg.modelDisplayName)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)

                Text("· \(msg.providerName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                if msg.isSynthesis {
                    DSBadge(text: String(localized: "裁判汇总"), icon: "sparkles", style: .accent(theme))
                }
            }

            if isOutdatedSynthesis {
                Text("原答案已更新，此汇总已过期，不会用于后续上下文。请重新汇总。")
                    .font(.caption)
                    .foregroundStyle(DS.StatusText.warning)
            }

            // Answer content immediately visible
            MessageRowView(
                message: msg,
                isCompactCard: true,
                availableCompareTargets: availableCompareTargets,
                actions: cardActions(for: msg)
            )
            .environment(\.arenaReasoningExpanded, sideBySideLayout ? syncedReasoningExpanded : nil)
            .environment(\.arenaReasoningSelection, sideBySideLayout ? Binding($syncedReasoningExpanded) : nil)

            Divider().opacity(0.45)

            // Action controls cleanly anchored at card bottom
            let followUpButton = Button { onFollowUp(msg) } label: {
                if msg.isSelectedInGroup {
                    Label("当前追问回复", systemImage: "checkmark.circle.fill")
                        .lineLimit(1)
                } else {
                    Text("沿这条回答追问")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(isGenerating || (msg.isSynthesis && (!ArenaSynthesis.isComplete(msg) || isOutdatedSynthesis)))

            if msg.isSelectedInGroup, ArenaSynthesis.isComplete(msg) {
                let rationaleButton = Button("记录采纳理由") { decision = ArenaDecision.capture(selected: msg, peers: messages) }
                    .lineLimit(1)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isGenerating)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Spacing.sm) {
                        followUpButton
                        rationaleButton
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        followUpButton
                        rationaleButton
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(spacing: DS.Spacing.sm) {
                    followUpButton
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(compactPadding ? DS.Spacing.sm : DS.Spacing.md)
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(
                topLeadingRadius: DS.Radius.md,
                bottomLeadingRadius: DS.Radius.md,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0,
                style: .continuous
            )
            .fill(Color(hex: msg.accentHex).opacity(0.85))
            .frame(width: 3)
        }
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                .strokeBorder(
                    msg.isSelectedInGroup ? theme.tintColor.opacity(0.45) : DS.Surface.hairline,
                    lineWidth: 1
                )
        )
    }
}

struct ComparisonGridMetrics: Equatable {
    var width: CGFloat = 0
    var division: CGRect?

    init(width: CGFloat = 0, division: CGRect? = nil) {
        self.width = width
        self.division = division
    }

    init(_ proxy: GeometryProxy) {
        width = proxy.size.width
        if #available(iOS 27.1, *) {
            let bounds = CGRect(origin: .zero, size: proxy.size)
            division = proxy.reservedRegions(kind: .division).compactMap { region -> CGRect? in
                guard region.frame.height > region.frame.width else { return nil }
                let expanded = CGRect(
                    x: region.frame.minX - region.margins.leading,
                    y: region.frame.minY - region.margins.top,
                    width: region.frame.width + region.margins.leading + region.margins.trailing,
                    height: region.frame.height + region.margins.top + region.margins.bottom
                ).intersection(bounds)
                guard !expanded.isNull, expanded.minX > 0, expanded.maxX < width else { return nil }
                return expanded
            }.first
        }
    }

    func columns(count: Int, spacing: CGFloat, minimumColumnWidth: CGFloat = 240) -> [GridItem] {
        if let division, count > 1 {
            let gutter = max(spacing, division.width)
            let left = division.midX - gutter / 2
            let right = width - division.midX - gutter / 2
            if left >= minimumColumnWidth && right >= minimumColumnWidth {
                return [GridItem(.fixed(left), spacing: gutter, alignment: .top),
                        GridItem(.fixed(right), spacing: 0, alignment: .top)]
            }
        }
        return Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .top), count: count)
    }
}
