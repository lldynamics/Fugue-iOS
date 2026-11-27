import SwiftUI
import UIKit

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

struct ImageFullScreenSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    let swiftUIImage = Image(uiImage: image)
                    ShareLink(item: swiftUIImage, preview: SharePreview(String(localized: "图片"), image: swiftUIImage)) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(.white)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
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
