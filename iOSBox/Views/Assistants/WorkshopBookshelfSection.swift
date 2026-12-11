import SwiftUI

struct WorkshopBookshelfSection: View {
    let books: [BookVolume]
    let readingStates: [ShelfReadingState]
    let ocrQueue: BackgroundPDFOCRQueue
    let importingBook: Bool
    let theme: DS.AccentTheme
    let onStartLibraryDiscussion: () -> Void
    let onPickBookFile: () -> Void
    let onShowReadingNotes: () -> Void
    let onStartKnowledgeChat: (BookVolume, Bool) -> Void
    let onCreateBookFriend: (BookVolume) -> Void
    let onRemoveBook: (BookVolume) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Section {
            if books.isEmpty {
                LocalReadingSampleButton()
            } else {
                NavigationLink { SemanticShelfView() } label: {
                    Label("书架语义检索", systemImage: "text.magnifyingglass")
                }
                    .accessibilityIdentifier("bookshelf.semanticSearch")
                Button(action: onStartLibraryDiscussion) {
                    Label("用一组资料新建对话", systemImage: "books.vertical")
                }
            }
            Button(action: onPickBookFile) {
                if importingBook {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取书中资料…")
                    }
                } else {
                    Label("从文件导入书籍", systemImage: "book.badge.plus")
                }
            }
            .disabled(importingBook)
            Button(action: onShowReadingNotes) {
                DSRowLabel(title: "阅读笔记", systemImage: "book.pages")
            }

            ForEach(ocrQueue.orderedJobs) { job in
                PDFOCRJobRow(job: job, queue: ocrQueue, theme: theme)
                    .padding(.vertical, 4)
            }

            let positions = BookshelfReadingMetrics.savedChapterMap(from: readingStates)
            ForEach(books) { book in
                shelfRow(book, savedChapter: positions[book.id])
                    .padding(.vertical, 2)
                    .contextMenu { newBookDiscussionButton(for: book) }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) { newBookDiscussionButton(for: book) }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            onRemoveBook(book)
                        } label: {
                            Label("从书架移除", systemImage: "trash")
                        }
                    }
            }
        } header: {
            Text("我的书架（\(books.count)）")
        } footer: {
            Text("支持 EPUB、TXT、Markdown 和 PDF（含扫描版离线文字识别）。正文保存在本机，并随完整备份导出。")
        }
    }

    private func newBookDiscussionButton(for book: BookVolume) -> some View {
        Button {
            onStartKnowledgeChat(book, true)
        } label: {
            Label("新开讨论", systemImage: "square.and.pencil")
        }
    }

    private func shelfRow(_ book: BookVolume, savedChapter: Int?) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: DS.Spacing.md) {
                // Same generated cover as the library shelf so a book looks identical everywhere.
                BookshelfBookCover(
                    title: nil,
                    color: BookshelfReadingMetrics.coverColor(for: book),
                    width: 34,
                    height: 46,
                    cornerRadius: DS.Radius.xs / 2,
                    spineWidth: 4
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: book.title).font(.headline).foregroundStyle(.primary)
                    if let chapter = savedChapter, !book.chapterTitles.isEmpty {
                        let index = min(max(0, chapter), book.chapterTitles.count - 1)
                        let title = book.chapterTitles[index]
                        Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title)")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("shelf.progress")
                    } else {
                        Text("共 \(book.chapterTitles.count) 节").foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                if large { shelfMenu(book) }
            }
            Button {
                onStartKnowledgeChat(book, false)
            } label: {
                Text(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"))
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(maxWidth: large ? .infinity : nil)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(theme.softFill, in: Capsule())
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))
            if !large { shelfMenu(book) }
        }
    }

    private func shelfMenu(_ book: BookVolume) -> some View {
        Menu {
            newBookDiscussionButton(for: book)
            Button {
                onCreateBookFriend(book)
            } label: {
                Label("创建角色", systemImage: "person.badge.plus")
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
        }
        .accessibilityLabel(Text("《\(book.title)》的书籍操作"))
    }
}
