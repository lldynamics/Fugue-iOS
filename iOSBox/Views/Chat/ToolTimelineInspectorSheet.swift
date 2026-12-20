import SwiftData
import SwiftUI
import UIKit

struct ToolTimelineInspectorSheet: View {
    let message: ChatMessage
    let initialSelectedCallID: String?
    var onRegenerate: (@MainActor () -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(AppEnvironment.self) private var injectedAppEnvironment: AppEnvironment?
    @State private var selectedCallID: String?
    @State private var copiedField: String?
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var toolCalls: [ToolCallRecord] {
        if message.isStreaming,
           let live = (injectedAppEnvironment ?? .shared).sessionStore.slotState(for: message.id)?.liveToolCalls,
           !live.isEmpty {
            return live
        }
        return message.assistanceMetadata.toolCalls
    }

    private var resolvedSelectedCall: ToolCallRecord? {
        if let selectedCallID, let match = toolCalls.first(where: { $0.id == selectedCallID }) {
            return match
        }
        if let initialSelectedCallID, let match = toolCalls.first(where: { $0.id == initialSelectedCallID }) {
            return match
        }
        if let firstIssue = toolCalls.first(where: { !$0.succeeded && $0.effectiveStatus.isTerminal }) {
            return firstIssue
        }
        return toolCalls.first
    }

    private var roundCount: Int {
        Set(toolCalls.map(\.effectiveRound)).count
    }

    private var succeededCount: Int {
        toolCalls.filter { $0.effectiveStatus == .succeeded }.count
    }

    private var failedCount: Int {
        toolCalls.filter { $0.effectiveStatus == .failed }.count
    }

    private var deniedCount: Int {
        toolCalls.filter { $0.effectiveStatus == .denied }.count
    }

    private var skippedCount: Int {
        toolCalls.filter { $0.effectiveStatus == .cancelled }.count
    }

    private var hasIssue: Bool {
        failedCount > 0 || deniedCount > 0 || skippedCount > 0
    }

    private var totalDurationMs: Int? {
        let durations = toolCalls.compactMap(\.durationMs)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    var body: some View {
        NavigationStack {
            Group {
                if toolCalls.isEmpty {
                    ContentUnavailableView {
                        Label("暂无工具调用记录", systemImage: "wrench.and.screwdriver")
                    }
                } else {
                    List {
                        overviewSection

                        if toolCalls.count > 1 {
                            stepsSection
                        }

                        if let call = resolvedSelectedCall {
                            metadataSection(for: call)
                            argumentsSection(for: call)
                            outputSection(for: call)
                        }

                        if !message.isStreaming, hasIssue, let onRegenerate {
                            Section {
                                Button {
                                    onRegenerate()
                                    dismiss()
                                } label: {
                                    Label("重新生成回复", systemImage: "arrow.clockwise")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("tool.inspector.regenerate")
                            }
                        }
                    }
                }
            }
            .navigationTitle("工具调用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !toolCalls.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            copyText(formattedTraceSummary(), field: "summary")
                        } label: {
                            Label(
                                copiedField == "summary" ? String(localized: "已复制") : String(localized: "复制摘要"),
                                systemImage: copiedField == "summary" ? "checkmark" : "doc.on.doc"
                            )
                        }
                    }
                }
            }
            .onAppear {
                if selectedCallID == nil {
                    selectedCallID = initialSelectedCallID ?? resolvedSelectedCall?.id
                }
            }
        }
        .presentationDetents(horizontalSizeClass == .regular ? [.large] : [.medium, .large])
    }

    private var overviewSection: some View {
        Section("本轮概览") {
            LabeledContent("调用总数", value: "\(toolCalls.count)")
            if roundCount > 1 {
                LabeledContent("执行轮次", value: "\(roundCount)")
            }
            if let totalMs = totalDurationMs {
                LabeledContent("工具总耗时", value: ToolCallRecord.formattedDuration(totalMs))
            }
            HStack(spacing: DS.Spacing.sm) {
                if succeededCount > 0 {
                    statusChip(String(localized: "成功 \(succeededCount)"), tint: DS.StatusText.success)
                }
                if failedCount > 0 {
                    statusChip(String(localized: "失败 \(failedCount)"), tint: DS.StatusText.warning)
                }
                if deniedCount > 0 {
                    statusChip(String(localized: "已拒绝 \(deniedCount)"), tint: DS.StatusText.warning)
                }
                if skippedCount > 0 {
                    statusChip(String(localized: "已跳过 \(skippedCount)"), tint: .secondary)
                }
            }
        }
    }

    private var stepsSection: some View {
        Section("执行步骤") {
            ForEach(Array(toolCalls.enumerated()), id: \.element.id) { index, call in
                let isSelected = call.id == resolvedSelectedCall?.id
                Button {
                    selectedCallID = call.id
                } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        Text("#\(index + 1)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .leading)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: DS.Spacing.xs) {
                                Text(call.displayTitle)
                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                if roundCount > 1 {
                                    Text("第 \(call.effectiveRound) 轮")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let server = call.serverName, !server.isEmpty {
                                Text(verbatim: server)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Text(call.statusTitle)
                            .font(.caption)
                            .foregroundStyle(statusColor(for: call.effectiveStatus))

                        if let ms = call.durationMs {
                            Text(ToolCallRecord.formattedDuration(ms))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func metadataSection(for call: ToolCallRecord) -> some View {
        Section("步骤信息") {
            LabeledContent("工具", value: call.displayTitle)
            if let raw = call.rawToolName, !raw.isEmpty {
                LabeledContent("标识符") {
                    Text(verbatim: ApprovalVisibleText.render(raw))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            LabeledContent("来源", value: call.kindTitle)
            if let server = call.serverName, !server.isEmpty {
                LabeledContent("MCP 服务", value: server)
            }
            LabeledContent("轮次", value: String(localized: "第 \(call.effectiveRound) 轮"))
            LabeledContent("状态") {
                Text(call.statusTitle)
                    .foregroundStyle(statusColor(for: call.effectiveStatus))
            }
            if let ms = call.durationMs {
                LabeledContent("耗时", value: ToolCallRecord.formattedDuration(ms))
            }
            if let code = call.httpStatus {
                LabeledContent("HTTP", value: String(code))
            }
            if let startedAt = call.startedAt {
                LabeledContent("开始时间", value: startedAt.formatted(date: .omitted, time: .standard))
            }
            if message.isStreaming, call.effectiveStatus.isActive, let convID = message.conversation?.id {
                Button(role: .destructive) {
                    (injectedAppEnvironment ?? .shared).chat.tools.cancelOrSkipToolCall(id: call.id, in: convID)
                } label: {
                    Label("跳过此步骤", systemImage: "forward.end")
                }
            }
            if let record = loadRequestRecord(id: call.requestRecordID) {
                NavigationLink {
                    RequestRecordDetailView(record: record)
                } label: {
                    Label("查看请求账单记录", systemImage: "chart.bar.doc.horizontal")
                }
            }
        }
    }

    private func argumentsSection(for call: ToolCallRecord) -> some View {
        let rawText = (call.argumentsPreview?.isEmpty == false ? call.argumentsPreview : nil)
            ?? (call.argumentsSummary.isEmpty ? nil : call.argumentsSummary)
        return Section {
            if call.argumentsTruncated == true {
                Text("已按安全上限截断预览（最多 4 KB）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let rawText {
                Text(verbatim: ApprovalVisibleText.render(rawText))
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("无参数")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("参数")
                Spacer()
                if let rawText {
                    Button(copiedField == "args-\(call.id)" ? String(localized: "已复制") : String(localized: "复制")) {
                        copyText(rawText, field: "args-\(call.id)")
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func outputSection(for call: ToolCallRecord) -> some View {
        let rawOutput = (call.outputPreview?.isEmpty == false ? call.outputPreview : nil)
            ?? (call.resultSummary.isEmpty ? nil : call.resultSummary)
        return Section {
            if call.effectiveKind == .mcp {
                Text("外部 MCP 工具输出属于不受信任内容，已对控制字符进行可见化转义。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let errorDetail = call.errorDetail, !errorDetail.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("错误信息", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.StatusText.warning)
                    Text(verbatim: ApprovalVisibleText.render(errorDetail))
                        .font(.footnote)
                        .textSelection(.enabled)
                }
            }
            if call.outputTruncated == true {
                Text("已按安全上限截断预览（最多 8 KB）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let rawOutput {
                Text(verbatim: ApprovalVisibleText.render(rawOutput))
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if call.errorDetail == nil {
                Text("暂无输出")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("输出")
                Spacer()
                if let rawOutput {
                    Button(copiedField == "out-\(call.id)" ? String(localized: "已复制") : String(localized: "复制")) {
                        copyText(rawOutput, field: "out-\(call.id)")
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func statusChip(_ label: String, tint: Color) -> some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, DS.Spacing.xs)
            .padding(.vertical, 3)
            .background(DS.Surface.neutralChipFill, in: Capsule())
    }

    private func statusColor(for status: ToolCallStatus) -> Color {
        switch status {
        case .succeeded: return DS.StatusText.success
        case .failed, .denied, .awaitingApproval: return DS.StatusText.warning
        case .queued, .running, .cancelled: return .secondary
        }
    }

    private func copyText(_ text: String, field: String) {
        UIPasteboard.general.string = text
        copiedField = field
    }

    private func loadRequestRecord(id: UUID?) -> RequestRecord? {
        guard let id else { return nil }
        var descriptor = FetchDescriptor<RequestRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func formattedTraceSummary() -> String {
        toolCalls.enumerated().map { idx, call in
            var lines: [String] = []
            let duration = call.durationMs.map { " (\(ToolCallRecord.formattedDuration($0)))" } ?? ""
            lines.append("\(idx + 1). [R\(call.effectiveRound)] \(call.displayTitle) · \(call.statusTitle)\(duration)")
            if let args = call.argumentsPreview ?? (call.argumentsSummary.isEmpty ? nil : call.argumentsSummary) {
                lines.append("Args: \(args)")
            }
            if let error = call.errorDetail, !error.isEmpty {
                lines.append("Error: \(error)")
            } else if let out = call.outputPreview ?? (call.resultSummary.isEmpty ? nil : call.resultSummary) {
                lines.append("Output: \(out)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}
