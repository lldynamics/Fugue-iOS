import SwiftUI

/// Make invisible formatting explicit while leaving the actual outbound value unchanged.
enum ApprovalVisibleText {
    static func render(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            let value = scalar.value
            let hidden = (CharacterSet.controlCharacters.contains(scalar) && value != 0x0A)
                || value == 0x061C || value == 0x200B || value == 0x200E || value == 0x200F
                || value == 0x2028 || value == 0x2029 || (0x202A...0x202E).contains(value)
                || (0x2066...0x2069).contains(value) || value == 0x2060 || value == 0xFEFF
            if hidden { result += String(format: "\\u{%04X}", value) }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }
}

/// Approval controls are bound to one pending request by the caller's .id.
struct MCPInlineApprovalView: View {
    let title: String
    let endpoint: URL
    let argumentsJSON: String
    let resolve: (WebpageApprovalDecision, Bool) -> Void

    @State private var expanded = false
    @State private var pageStarts: [String.Index] = []
    @State private var pageBottomSeen = false

    var body: some View {
        let preview = MCPApprovalArguments.page(in: argumentsJSON, limit: MCPApprovalArguments.previewLimit)
        let page = expanded ? MCPApprovalArguments.page(in: argumentsJSON, from: pageStarts.last) : preview
        let canAllow = pageBottomSeen && (preview.next == nil || (expanded && page.next == nil))

        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text("确认调用外部 MCP 工具？").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(verbatim: ApprovalVisibleText.render(title)).bold()
                    Text(verbatim: ApprovalVisibleText.render(endpoint.absoluteString))
                    if preview.next != nil && !expanded {
                        Text("参数预览（已截断）", tableName: "MCPApproval").font(.caption.bold())
                    }
                    Text(verbatim: ApprovalVisibleText.render(String(page.text)))
                        .font(.footnote.monospaced())
                        .accessibilityIdentifier("mcp.approval.arguments")
                    Color.clear.frame(height: 1)
                        .onScrollVisibilityChange(threshold: 0.5) { visible in
                            if visible { pageBottomSeen = true }
                        }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: expanded ? 200 : 88)
            .id(expanded ? pageStarts.count + 1 : 0)

            if preview.next != nil && !expanded {
                Button {
                    expanded = true
                    pageBottomSeen = false
                } label: {
                    Label {
                        Text("查看完整参数", tableName: "MCPApproval")
                    } icon: {
                        Image(systemName: "text.magnifyingglass")
                    }
                }
                .accessibilityIdentifier("mcp.approval.expand")
            } else if expanded && (!pageStarts.isEmpty || page.next != nil) {
                HStack {
                    Button("上一页") {
                        if !pageStarts.isEmpty { pageBottomSeen = false; pageStarts.removeLast() }
                    }
                    .disabled(pageStarts.isEmpty)
                    Text("第 \(pageStarts.count + 1) 页").font(.caption)
                    Button("下一页") {
                        if let next = page.next { pageBottomSeen = false; pageStarts.append(next) }
                    }
                    .disabled(page.next == nil || !pageBottomSeen)
                    .accessibilityIdentifier("mcp.approval.nextPage")
                }
            }

            if !canAllow {
                Text("查看完整参数至最后一页后可放行，也可直接拒绝。", tableName: "MCPApproval")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("允许本次") { resolve(.allow, false) }
                    .disabled(!canAllow)
                    .accessibilityIdentifier("mcp.approval.allow")
                Button("拒绝", role: .cancel) { resolve(.deny, false) }
                    .accessibilityIdentifier("mcp.approval.deny")
            }
            .buttonStyle(.bordered)
            Button("本对话信任此工具") { resolve(.allow, true) }
                .disabled(!canAllow)
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }
}
