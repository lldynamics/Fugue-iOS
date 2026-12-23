import PDFKit
import SwiftUI
import UIKit
import FugueCore

struct SelectableTextRepresentable: UIViewRepresentable {
    let text: String
    @Binding var selection: String?
    var selectedRange: Binding<NSRange?>? = nil
    var identifier = "reply.selectText"

    final class Coordinator: NSObject, UITextViewDelegate {
        let selection: Binding<String?>
        var selectedRange: Binding<NSRange?>?
        init(_ selection: Binding<String?>, _ selectedRange: Binding<NSRange?>?) {
            self.selection = selection
            self.selectedRange = selectedRange
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            selection.wrappedValue = textView.selectedTextRange.flatMap { $0.isEmpty ? nil : textView.text(in: $0) }
            selectedRange?.wrappedValue = textView.selectedRange.length > 0 ? textView.selectedRange : nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection, selectedRange) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.accessibilityIdentifier = identifier
        tv.adjustsFontForContentSizeCategory = true
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = .clear
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.textColor = .label
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 20, right: 12)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }
}

struct TextSelectionSheet: View {
    let text: String
    var onQuote: ((String) -> Void)? = nil
    @State private var selection: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectableTextRepresentable(text: text, selection: $selection)
                .navigationTitle("选择文本")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("复制原文") {
                            UIPasteboard.general.string = text
                            dismiss()
                        }
                        Button("复制纯文本") {
                            UIPasteboard.general.string = PlainTextFormatter.format(text)
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                    if let onQuote {
                        ToolbarItem(placement: .bottomBar) {
                            Button("引用选中文字追问") {
                                guard let selection, !selection.isEmpty else { return }
                                onQuote(selection)
                                dismiss()
                            }
                            .disabled(selection?.isEmpty != false)
                            .accessibilityIdentifier("reply.quoteSelection")
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImage(in: scrollView)
        }

        func centerImage(in scrollView: UIScrollView) {
            guard let imageView else { return }
            let boundsSize = scrollView.bounds.size
            let contentSize = scrollView.contentSize
            let offsetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
            let offsetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
            imageView.center = CGPoint(x: contentSize.width * 0.5 + offsetX, y: contentSize.height * 0.5 + offsetY)
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.05 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let targetScale = min(scrollView.maximumZoomScale, 2.5)
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let zoomRect = CGRect(x: point.x - width * 0.5, y: point.y - height * 0.5, width: width, height: height)
                scrollView.zoom(to: zoomRect, animated: true)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 6.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .black
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = true
        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        guard let imageView = context.coordinator.imageView else { return }
        if imageView.image !== image {
            imageView.image = image
            scrollView.setZoomScale(1.0, animated: false)
        }
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        if scrollView.zoomScale <= 1.01 {
            imageView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
        }
        context.coordinator.centerImage(in: scrollView)
    }
}

struct ImageFullScreenSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ZoomableImageView(image: image)
                .ignoresSafeArea()
                .background(Color.black.ignoresSafeArea())
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        let swiftUIImage = Image(uiImage: image)
                        ShareLink(item: swiftUIImage, preview: SharePreview(String(localized: "图片"), image: swiftUIImage)) {
                            Image(systemName: "square.and.arrow.up")
                                .foregroundStyle(.white)
                        }
                        Button {
                            UIPasteboard.general.image = image
                            copied = true
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(copied ? .green : .white)
                        }
                        .accessibilityLabel(copied ? String(localized: "已复制") : String(localized: "复制图片"))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { dismiss() }
                            .foregroundStyle(.white)
                    }
                }
        }
    }
}

private struct ReadOnlyPDFPreview: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        view.document = PDFDocument(data: data)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {}
}

struct SentDocumentPreviewSheet: View {
    let attachment: MessageAttachment
    @Environment(\.dismiss) private var dismiss
    @State private var pdfData: Data?
    @State private var chunks: [String] = []

    nonisolated static func textChunks(_ text: String) -> [String] {
        var start = text.startIndex
        var result: [String] = []
        while start < text.endIndex {
            let end = text.index(start, offsetBy: 4_096, limitedBy: text.endIndex) ?? text.endIndex
            result.append(String(text[start..<end]))
            start = end
        }
        return result
    }
    @State private var textContent: String?
    @State private var isLoading = true
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView(String(localized: "正在加载文档…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let pdfData, attachment.mimeType == "application/pdf" {
                    ReadOnlyPDFPreview(data: pdfData)
                        .ignoresSafeArea(edges: .bottom)
                } else if let textContent, !textContent.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(chunks.indices, id: \.self) { index in
                                Text(verbatim: chunks[index])
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding()
                    }
                } else {
                    ContentUnavailableView {
                        Label("暂无可预览内容", systemImage: "doc.text")
                    } description: {
                        Text(verbatim: "\(attachment.fileName) · \(attachment.formattedSize)")
                    }
                }
            }
            .background(DS.Surface.canvas)
            .navigationTitle(attachment.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if let textContent, !textContent.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            UIPasteboard.general.string = textContent
                            copied = true
                        } label: {
                            Label(copied ? String(localized: "已复制") : String(localized: "复制"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                    }
                }
            }
            .task(id: attachment.id) {
                let item = attachment
                let (loadedPDF, loadedText, parts) = await Task.detached(priority: .userInitiated) {
                    let pdf = item.mimeType == "application/pdf"
                        ? item.hydratedData(from: .shared, maximumBytes: MessageAttachment.maximumRequestBinaryBytes)
                        : nil
                    let text = item.hydratedExtractedText(from: .shared)
                    return (pdf, text, pdf == nil ? Self.textChunks(text ?? "") : [])
                }.value
                guard !Task.isCancelled else { return }
                pdfData = loadedPDF
                chunks = parts
                textContent = loadedText
                isLoading = false
            }
        }
        .presentationSizing(.page)
    }
}

struct ExportSharePayload: Identifiable {
    let id = UUID()
    let url: URL
}

struct ReplyActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct MessageEditResendSheet: View {
    @State var draftText: String
    let hasAttachments: Bool
    let onResend: @MainActor (String) -> Void
    @FocusState private var editFieldFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        NavigationStack {
            VStack(spacing: DS.Spacing.md) {
                TextEditor(text: $draftText)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .focused($editFieldFocused)
                    .padding(DS.Spacing.sm)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    )
                    .padding()
                    .onAppear {
                        editFieldFocused = true
                    }

                Text("保存后将生成新的对话分支并保留原有历史记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, DS.Spacing.md)
            }
            .navigationTitle("编辑提问并重发")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    let canResend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments
                    Button("重新发送") {
                        let updated = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !updated.isEmpty || hasAttachments else { return }
                        onResend(updated)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canResend)
                }
            }
        }
        .presentationDetents(horizontalSizeClass == .regular ? [.large] : [.medium, .large])
    }
}

struct MessageRowSheetHost: ViewModifier {
    @Binding var sheet: MessageRowSheet?
    var alert: Binding<ChatAlertItem?>? = nil
    @State private var pendingResend: (String, @MainActor (String) -> Void)?
    @State private var pendingSelectedQuote: (String, @MainActor (String) -> Void)?
    @State private var pendingRegenerate: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content
            .sheet(item: $sheet, onDismiss: {
                if let (updated, action) = pendingResend {
                    pendingResend = nil
                    action(updated)
                }
                if let (quote, handler) = pendingSelectedQuote {
                    pendingSelectedQuote = nil
                    handler(quote)
                }
                if let regenerate = pendingRegenerate {
                    pendingRegenerate = nil
                    regenerate()
                }
            }) { active in
                switch active {
                case .previewImage(let wrapper):
                    ImageFullScreenSheet(image: wrapper.image)
                case .previewDocument(let doc):
                    SentDocumentPreviewSheet(attachment: doc)
                case .textSelection(_, let text, let onQuote):
                    TextSelectionSheet(text: text, onQuote: onQuote.map { handler in
                        { pendingSelectedQuote = ($0, handler) }
                    })
                case .editMessage(_, let initialText, let hasAttachments, let onResend):
                    MessageEditResendSheet(draftText: initialText, hasAttachments: hasAttachments) { updated in
                        pendingResend = (updated, onResend)
                    }
                case .workDocument(let doc, let message):
                    WorkDocumentEditor(seed: doc, message: message)
                case .workshop(_, let text, let action):
                    NavigationStack {
                        ModelWorkshop(mode: .local, input: text, action: action)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { sheet = nil } } }
                    }
                case .collect(_, let text):
                    NavigationStack {
                        Form {
                            CollectActions(text: text)
                            Section("选中内容") { Text(verbatim: text).textSelection(.enabled) }
                        }
                        .navigationTitle("加入项目或学习目标")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("完成") { sheet = nil } }
                    }
                case .shareImage(let message):
                    ReplyImagePreview(message: message)
                case .meetingReminders(let message):
                    MeetingRemindersSheet(reply: message)
                case .practiceMaterial(let material):
                    LearningMaterialSheet(material: material)
                case .claimCheck(_, let message, let text, let version, let sources, let onOpenCitation):
                    ClaimCheckSheet(
                        message: message,
                        version: version,
                        sources: sources,
                        open: onOpenCitation,
                        allowedBook: message.conversation?.activeBookFriend?.bookID,
                        chapterLimits: message.conversation?.readingChapterLimits ?? [:],
                        claim: text
                    )
                case .toolTimeline(let message, let selectedCallID, let onRegenerate):
                    ToolTimelineInspectorSheet(
                        message: message,
                        initialSelectedCallID: selectedCallID,
                        onRegenerate: onRegenerate.map { fn in
                            { @MainActor in pendingRegenerate = fn }
                        }
                    )
                case .exportShare(let payload):
                    ReplyActivityShareSheet(items: [payload.url])
                }
            }
            .alert(
                alert?.wrappedValue?.title ?? "",
                isPresented: Binding(
                    get: { alert?.wrappedValue != nil },
                    set: { if !$0 { alert?.wrappedValue = nil } }
                )
            ) {
                Button("好", role: .cancel) { alert?.wrappedValue = nil }
            } message: {
                Text(alert?.wrappedValue?.message ?? "")
            }
    }
}
