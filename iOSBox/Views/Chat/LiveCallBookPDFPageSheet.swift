import AVFAudio
import FugueCore
import FugueLLM
import PDFKit
import PhotosUI
import SwiftData
import SwiftUI
import FuguePersistence

struct LiveCallBookPDFPageSheet: View {
    @Environment(AppEnvironment.self) private var appEnvironment: AppEnvironment?
    @concurrent
    static func loadPDFs(_ ids: [UUID], in container: ModelContainer) async -> [(id: UUID, title: String, pdfURL: URL)] {
        let context = ModelContext(container)
        return ids.compactMap { id in
            guard !Task.isCancelled, BookPDFSourceStore.shared.hasOriginalPDF(for: id) else { return nil }
            var fetch = FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == id })
            fetch.fetchLimit = 1
            guard let book = try? context.fetch(fetch).first else { return nil }
            return (book.id, book.title, BookPDFSourceStore.shared.fileURL(for: id))
        }
    }

    let books: [(id: UUID, title: String, pdfURL: URL)]
    let onSendPage: (UIImage, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedBookIndex = 0
    @State private var pageIndex = 0
    @State private var pageCount = 1
    private struct Page: Equatable {
        let url: URL
        let index: Int
    }
    @State private var rendered: (Page, UIImage?)?
    private var page: Page? { activeBook.map { Page(url: $0.pdfURL, index: pageIndex) } }
    private var previewImage: UIImage? { rendered?.0 == page ? rendered?.1 : nil }

    private var theme: DS.AccentTheme { (appEnvironment ?? .shared).preferences.accentTheme }

    private var activeBook: (id: UUID, title: String, pdfURL: URL)? {
        guard books.indices.contains(selectedBookIndex) else { return books.first }
        return books[selectedBookIndex]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: DS.Spacing.md) {
                if books.count > 1 {
                    Picker("选择书籍", selection: $selectedBookIndex) {
                        ForEach(Array(books.enumerated()), id: \.offset) { idx, book in
                            Text(book.title).tag(idx)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, DS.Spacing.md)
                }

                Group {
                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                            )
                    } else {
                        ContentUnavailableView("无法预览此 PDF 页面", systemImage: "doc.questionmark")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, DS.Spacing.md)

                HStack(spacing: DS.Spacing.md) {
                    pageStepButton("chevron.left", disabled: pageIndex <= 0, step: -1)
                    Text("第 \(pageIndex + 1) / \(max(1, pageCount)) 页")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                    pageStepButton("chevron.right", disabled: pageIndex + 1 >= pageCount, step: 1)
                }

                Button {
                    guard let book = activeBook, let previewImage else { return }
                    let caption = String(localized: "这是《\(book.title)》第 \(pageIndex + 1) 页的画面，请结合当前讨论查看。")
                    onSendPage(previewImage, caption)
                    dismiss()
                } label: {
                    Label("发送这一页到通话", systemImage: "paperplane.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(theme.solidForeground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(previewImage == nil)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.bottom, DS.Spacing.md)
            }
            .padding(.top, DS.Spacing.sm)
            .background(DS.Surface.grouped.ignoresSafeArea())
            .navigationTitle("发送书页画面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onChange(of: selectedBookIndex) { _, _ in pageIndex = 0 }
            .task(id: page) {
                guard let page else { rendered = nil; pageCount = 0; return }
                let result = await Self.render(page)
                guard !Task.isCancelled, self.page == page else { return }
                pageCount = result.count
                if page.index >= pageCount { pageIndex = 0 }
                rendered = (page, result.image)
            }
        }
    }

    private func pageStepButton(_ systemImage: String, disabled: Bool, step: Int) -> some View {
        Button { pageIndex += step } label: {
            Image(systemName: systemImage).frame(width: 44, height: 44).background(DS.Surface.subtle, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    @concurrent
    private static func render(_ page: Page) async -> (count: Int, image: UIImage?) {
        guard let doc = PDFDocument(url: page.url), !Task.isCancelled else { return (0, nil) }
        let image = BookPDFSourceStore.renderCroppedRegion(
            pdfURL: page.url, pageIndex: page.index,
            normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), scale: 1.5
        )
        return (doc.pageCount, image)
    }
}
