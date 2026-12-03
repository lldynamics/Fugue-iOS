import PDFKit
import SwiftData
import SwiftUI

struct ConversationExportSheet: View {
    let conversation: Conversation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var format = Format.markdown
    @State private var selectsMessages = false
    @State private var selected = Set<UUID>()
    @State private var options = ConversationExporter.Options()
    @State private var previewURL: URL?
    @State private var error: String?
    @State private var preparing = false

    private enum Format { case markdown, pdf, image }

    private var messages: [ChatMessage] {
        ConversationTree.activeMessages(in: conversation).filter {
            $0.role == .user || $0.role == .assistant || $0.assistanceMetadata.sourceNotice != nil || $0.assistanceMetadata.isContextDivider
        }
    }

    private var selectedIDs: Set<UUID>? {
        selectsMessages ? selected.intersection(messages.map(\.id)) : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("文件格式", selection: $format) {
                        Text(verbatim: "Markdown").tag(Format.markdown)
                        Text(verbatim: "PDF").tag(Format.pdf)
                        Text("分享长图").tag(Format.image)
                    }
                    .pickerStyle(.segmented)
                    Picker("导出范围", selection: $selectsMessages) {
                        Text("当前分支").tag(false)
                        Text("勾选消息").tag(true)
                    }
                    if selectsMessages {
                        HStack(spacing: DS.Spacing.sm) {
                            Button("全选") {
                                selected = Set(messages.map(\.id))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("仅 AI") {
                                selected = Set(messages.filter { $0.role == .assistant }.map(\.id))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("清空") {
                                selected.removeAll()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()
                            Text("已选 \(selectedIDs?.count ?? 0)/\(messages.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        ForEach(messages) { message in
                            Button {
                                if !selected.insert(message.id).inserted { selected.remove(message.id) }
                            } label: {
                                HStack {
                                    Image(systemName: selected.contains(message.id) ? "checkmark.circle.fill" : "circle")
                                    VStack(alignment: .leading) {
                                        Text(message.role == .user ? String(localized: "提问") : ArenaSynthesis.visibleSpeakerName(for: message))
                                            .font(.caption).foregroundStyle(.secondary)
                                        Text(verbatim: message.content.isEmpty ? message.attachments.map(\.fileName).joined(separator: ", ") : message.content)
                                            .lineLimit(2).foregroundStyle(.primary)
                                    }
                                }
                            }
                            .accessibilityAddTraits(selected.contains(message.id) ? .isSelected : [])
                        }
                    }
                }
                if format == .image {
                    Section {
                        Text("长图展示所选范围最后 12 条有正文或附件的消息，每条正文最多 900 字。")
                        if let notice = ConversationExporter.shareCardContent(for: conversation, selectedIDs: selectedIDs).notice {
                            Text(verbatim: notice)
                        }
                    }
                } else {
                    Section("附加内容") {
                        Toggle("思考过程", isOn: $options.includesReasoning)
                        Toggle("系统提示词", isOn: $options.includesSystemPrompt)
                        Toggle("引文与来源", isOn: $options.includesReferences)
                    Toggle("附件名称", isOn: $options.includesAttachmentNames)
                    Toggle("表态者姓名", isOn: $options.includesReactionNames)
                    }
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(DS.StatusText.error)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider()
                    Button {
                        Task { await preparePreview() }
                    } label: {
                        HStack(spacing: 8) {
                            if preparing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "doc.text.magnifyingglass")
                            }
                            Text(preparing ? String(localized: "正在准备预览…") : String(localized: "预览导出文件"))
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(preparing || messages.isEmpty || selectedIDs?.isEmpty == true)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.sm)
                }
                .background(DS.Surface.drawer)
            }
            .disabled(preparing)
            .navigationTitle("分享与导出")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .navigationDestination(item: $previewURL) { url in ConversationExportPreview(url: url) }
            .onAppear {
                Task.detached(priority: .utility) {
                    iOSBoxApp.cleanupExpiredTemporaryExports()
                }
            }
        }
    }

    @MainActor
    private func preparePreview() async {
        guard !preparing else { return }
        preparing = true
        defer { preparing = false }
        error = nil
        let ids = selectedIDs
        guard !messages.isEmpty, ids?.isEmpty != true else { return }
        var selection = options
        selection.messageIDs = ids
        do {
            switch format {
            case .markdown:
                previewURL = try ConversationExporter.writeMarkdownFile(for: conversation, options: selection)
            case .pdf:
                previewURL = try await ConversationExporter.writePDFFile(for: conversation, options: selection)
            case .image:
                guard let url = try ConversationExporter.writeShareImageFile(for: conversation, colorScheme: colorScheme, selectedIDs: selection.messageIDs) else {
                    error = String(localized: "当前对话暂无可生成分享图的消息内容。")
                    return
                }
                previewURL = url
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct BatchExportSelection: Identifiable {
    let id = UUID()
    let ids: Set<UUID>
    let asPDF: Bool
}

struct BatchExportPreviewSheet: View {
    let selection: BatchExportSelection
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var options = ConversationExporter.Options()
    @State private var preparing = false
    @State private var previewURL: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("文件格式", value: selection.asPDF ? "PDF" : "Markdown")
                    Text("共 \(selection.ids.count) 段对话")
                }
                Section("附加内容") {
                    Toggle("思考过程", isOn: $options.includesReasoning)
                    Toggle("系统提示词", isOn: $options.includesSystemPrompt)
                    Toggle("引文与来源", isOn: $options.includesReferences)
                    Toggle("附件名称", isOn: $options.includesAttachmentNames)
                    Toggle("表态者姓名", isOn: $options.includesReactionNames)
                }
                Section {
                    Button { preparing = true } label: {
                        if preparing { ProgressView() } else { Label("预览导出文件", systemImage: "doc.text.magnifyingglass") }
                    }
                    if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
                }
            }
            .disabled(preparing)
            .navigationTitle("批量导出")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .navigationDestination(item: $previewURL) { url in ConversationExportPreview(url: url) }
            .task(id: preparing) {
                guard preparing else { return }
                defer { preparing = false }
                error = nil
                do {
                    if context.hasChanges { try context.save() }
                    let url = try await BatchArchiveExporter.writePreview(ids: selection.ids, container: context.container,
                                                                         asPDF: selection.asPDF, options: options)
                    guard !Task.isCancelled else {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                        return
                    }
                    previewURL = url
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
}

private struct ConversationExportPreview: View {
    let url: URL
    @State private var contents: Contents?
    @State private var copiedMarkdown = false

    private enum Contents {
        case markdown(String), image(UIImage), pdf(PDFDocument), failed
    }

    var body: some View {
        Group {
            switch contents {
            case .markdown(let text):
                ScrollView { Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
            case .image(let image):
                ScrollView { Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("分享长图") }
            case .pdf(let document):
                DocumentPDFView(document: document)
            case .failed:
                ContentUnavailableView("无法预览文件", systemImage: "doc.questionmark")
            case nil: ProgressView()
            }
        }
        .background(DS.Surface.canvas)
        .navigationTitle("导出预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .markdown(let text) = contents {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = text
                        copiedMarkdown = true
                        AppPreferences.shared.triggerLightHaptic()
                    } label: {
                        Label(
                            copiedMarkdown ? String(localized: "已复制") : String(localized: "复制"),
                            systemImage: copiedMarkdown ? "checkmark" : "doc.on.doc"
                        )
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                switch contents {
                case .markdown, .image, .pdf:
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                default: EmptyView()
                }
            }
        }
        .task(id: url) {
            switch url.pathExtension {
            case "pdf": contents = PDFDocument(url: url).map(Contents.pdf) ?? .failed
            case "png": contents = UIImage(contentsOfFile: url.path).map(Contents.image) ?? .failed
            default: contents = (try? String(contentsOf: url, encoding: .utf8)).map(Contents.markdown) ?? .failed
            }
        }
    }
}

struct DocumentPDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
