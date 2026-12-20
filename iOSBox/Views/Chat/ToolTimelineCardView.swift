import SwiftUI

struct ToolTimelineCardView: View {
    let toolCalls: [ToolCallRecord]
    let isStreaming: Bool
    let onSelectStep: (String?) -> Void
    var onSkipStep: ((String) -> Void)? = nil

    @State private var isExpanded = false
    @State private var hasUserToggled = false
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var hasActiveStep: Bool {
        isStreaming && toolCalls.contains { $0.effectiveStatus.isActive }
    }

    private var effectiveExpanded: Bool {
        hasUserToggled ? isExpanded : hasActiveStep
    }

    private var issueCount: Int {
        toolCalls.filter {
            switch $0.effectiveStatus {
            case .failed, .denied, .cancelled: return true
            case .queued, .awaitingApproval, .running, .succeeded: return false
            }
        }.count
    }

    private var totalDurationMs: Int? {
        let durations = toolCalls.compactMap(\.durationMs)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    private var distinctRounds: [Int] {
        var rounds: [Int] = []
        for call in toolCalls {
            let round = call.effectiveRound
            if !rounds.contains(round) {
                rounds.append(round)
            }
        }
        return rounds
    }

    private var headerTitle: String {
        if isStreaming {
            if toolCalls.contains(where: { $0.effectiveStatus == .awaitingApproval }) {
                return String(localized: "等待确认工具调用…")
            }
            if hasActiveStep {
                let completed = toolCalls.filter { $0.effectiveStatus.isTerminal }.count
                let current = min(toolCalls.count, completed + 1)
                return String(localized: "正在调用工具（\(current)/\(toolCalls.count)）")
            }
        }
        let base = String(localized: "已调用 \(toolCalls.count) 个工具")
        var parts = [base]
        if let totalMs = totalDurationMs, totalMs > 0 {
            parts.append(ToolCallRecord.formattedDuration(totalMs))
        }
        if issueCount > 0 {
            parts.append(String(localized: "\(issueCount) 项异常"))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(spacing: DS.Spacing.xs) {
                Button {
                    DS.Motion.withAccessibleAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        let current = effectiveExpanded
                        hasUserToggled = true
                        isExpanded = !current
                    }
                } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        if hasActiveStep {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: issueCount > 0 ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(issueCount > 0 ? DS.StatusText.warning : theme.readableText)
                                .accessibilityHidden(true)
                        }

                        Text(headerTitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(effectiveExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                Button {
                    onSelectStep(nil)
                } label: {
                    Text("详情")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .padding(.horizontal, DS.Spacing.xs)
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityIdentifier("tool.timeline.inspect")
            }
            .padding(.horizontal, DS.Spacing.md)
            .background(DS.Surface.subtle.opacity(0.82), in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
            .accessibilityIdentifier("tool.timeline.card")

            if effectiveExpanded {
                let rounds = distinctRounds
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    if rounds.count > 1 {
                        ForEach(rounds, id: \.self) { round in
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                Text("第 \(round) 轮")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, round == rounds.first ? 0 : DS.Spacing.xxs)

                                ForEach(toolCalls.filter { $0.effectiveRound == round }) { call in
                                    stepRow(call)
                                }
                            }
                        }
                    } else {
                        ForEach(toolCalls) { call in
                            stepRow(call)
                        }
                    }
                }
                .padding(.leading, DS.Spacing.sm + 2)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(theme.solidFill.opacity(0.55))
                        .frame(width: 2)
                }
                .padding(.leading, DS.Spacing.sm)
                .padding(.vertical, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    @ViewBuilder
    private func stepRow(_ call: ToolCallRecord) -> some View {
        let status = call.effectiveStatus
        let subtitle: String = {
            if !call.resultSummary.isEmpty && status.isTerminal {
                return ApprovalVisibleText.render(call.resultSummary)
            }
            if !call.argumentsSummary.isEmpty {
                return ApprovalVisibleText.render(call.argumentsSummary)
            }
            return call.statusTitle
        }()

        HStack(alignment: .center, spacing: DS.Spacing.xs) {
            Button {
                onSelectStep(call.id)
            } label: {
                HStack(alignment: .top, spacing: DS.Spacing.xs) {
                    statusIcon(for: status)
                        .frame(width: 14, height: 14)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: DS.Spacing.xs) {
                            Text(call.displayTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let serverName = call.serverName, !serverName.isEmpty {
                                Text(verbatim: serverName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Text(verbatim: subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    stepTrailingDuration(for: call)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 5)
                .padding(.horizontal, DS.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityIdentifier("tool.timeline.row.\(call.id)")

            if isStreaming, status.isActive, let onSkipStep {
                Button("跳过") {
                    onSkipStep(call.id)
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityIdentifier("tool.timeline.skip.\(call.id)")
            }
        }
    }

    @ViewBuilder
    private func statusIcon(for status: ToolCallStatus) -> some View {
        switch status {
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .awaitingApproval:
            Image(systemName: "hand.raised.fill")
                .font(.caption2)
                .foregroundStyle(DS.StatusText.warning)
        case .queued:
            Image(systemName: "clock")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(DS.StatusText.success)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(DS.StatusText.warning)
        case .denied:
            Image(systemName: "xmark.shield.fill")
                .font(.caption2)
                .foregroundStyle(DS.StatusText.warning)
        case .cancelled:
            Image(systemName: "forward.end.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func stepTrailingDuration(for call: ToolCallRecord) -> some View {
        if isStreaming, call.effectiveStatus == .running, let startedAt = call.startedAt {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let ms = max(0, Int(context.date.timeIntervalSince(startedAt) * 1000))
                Text(ToolCallRecord.formattedDuration(ms))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } else if let durationMs = call.durationMs {
            Text(ToolCallRecord.formattedDuration(durationMs))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            Text(call.statusTitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
