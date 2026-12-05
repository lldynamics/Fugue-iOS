import SwiftUI
import UIKit

struct MarkdownCopyButton: View {
    let text: String
    let idleTitle: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                copied = true
            }
            Task {
                try? await Task.sleep(for: .seconds(1.8))
                await MainActor.run {
                    DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                        copied = false
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                Text(copied ? String(localized: "已复制") : idleTitle)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(copied ? .green : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

struct MarkdownCardHeader: View {
    let title: String
    let copyText: String
    let copyTitle: String

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            MarkdownCopyButton(text: copyText, idleTitle: copyTitle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05))
    }
}

extension View {
    func markdownCardStyle() -> some View {
        self
            .background(DS.Surface.subtle)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
    }
}
