import SwiftUI

struct ReplyImagePreview: View {
    let message: ChatMessage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage?
    @State private var notice: String?
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.Spacing.md) {
                            Text("图片仅包含这条回复。").font(.subheadline).foregroundStyle(.secondary)
                            if let notice { Text(verbatim: notice).foregroundStyle(DS.StatusText.warning) }
                            Image(uiImage: image)
                                .resizable().scaledToFit()
                                .accessibilityLabel("分享图片")
                                .accessibilityIdentifier("reply.image.preview")
                        }.padding()
                    }
                    .safeAreaInset(edge: .bottom) {
                        let preview = Image(uiImage: image)
                        ShareLink(item: preview, preview: SharePreview("分享图片", image: preview)) {
                            Label("分享图片", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        }
                        .buttonStyle(.borderedProminent).padding()
                        .accessibilityIdentifier("reply.image.share")
                    }
                } else if unavailable {
                    ContentUnavailableView("无法生成分享图片", systemImage: "photo")
                } else { ProgressView() }
            }
            .navigationTitle("预览分享图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .task(id: colorScheme) {
                image = nil
                await Task.yield()
                guard !Task.isCancelled else { return }
                guard !message.isDeleted, let chat = message.conversation, !chat.isDeleted else {
                    unavailable = true
                    return
                }
                let selection: Set<UUID> = [message.id]
                let content = ConversationExporter.shareCardContent(for: chat, selectedIDs: selection)
                guard content.entries.count == 1, content.entries.first?.message.id == message.id else {
                    unavailable = true
                    return
                }
                notice = content.notice
                image = ConversationExporter.renderShareImage(for: chat, colorScheme: colorScheme, selectedIDs: selection, prepared: content)
                unavailable = image == nil
            }
        }
    }
}
