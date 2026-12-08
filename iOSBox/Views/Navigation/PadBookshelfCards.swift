import SwiftUI
import UIKit

struct PadBookCardCallbacks {
    let onStartReading: (BookVolume) -> Void
    let onOpenDetachedReader: (BookVolume, Int?) -> Void
    let onNewDiscussion: (BookVolume) -> Void
    let onCreateBookFriend: (BookVolume) -> Void
    let onRemoveBook: (BookVolume) -> Void
}

struct PadBookGridCard: View {
    let book: BookVolume
    let savedChapter: Int?
    let theme: DS.AccentTheme
    let callbacks: PadBookCardCallbacks

    var body: some View {
        let (_, currentIndex, progress) = BookshelfReadingMetrics.chapterProgress(for: book, savedChapter: savedChapter)
        let coverTint = BookshelfReadingMetrics.coverColor(for: book)

        PadBookCardShell(book: book, savedChapter: savedChapter, callbacks: callbacks) {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Button {
                    callbacks.onStartReading(book)
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .fill(coverTint)
                            .frame(height: 112)
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(Color.black.opacity(0.15))
                                    .frame(width: 10)
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                            }
                            .overlay(alignment: .topTrailing) {
                                Text("共 \(book.chapterTitles.count) 节")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.86))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.18), in: Capsule())
                                    .padding(10)
                            }

                        Text(verbatim: book.title)
                            .font(.system(.headline, design: .serif).weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    if let index = currentIndex, !book.chapterTitles.isEmpty {
                        let title = book.chapterTitles[index]
                        Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityIdentifier("shelf.progress")
                    } else {
                        Text("尚未开始阅读")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    ProgressView(value: progress)
                        .tint(coverTint)
                }

                HStack(spacing: DS.Spacing.xs) {
                    Button {
                        callbacks.onStartReading(book)
                    } label: {
                        Text(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(theme.softFill, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))

                    PadBookEllipsisMenu(book: book, savedChapter: savedChapter, callbacks: callbacks)
                }
            }
        }
    }
}

struct PadBookListRow: View {
    let book: BookVolume
    let savedChapter: Int?
    let callbacks: PadBookCardCallbacks

    var body: some View {
        let (_, currentIndex, progress) = BookshelfReadingMetrics.chapterProgress(for: book, savedChapter: savedChapter)
        let coverTint = BookshelfReadingMetrics.coverColor(for: book)

        PadBookCardShell(book: book, savedChapter: savedChapter, callbacks: callbacks) {
            HStack(spacing: DS.Spacing.md) {
                Button {
                    callbacks.onStartReading(book)
                } label: {
                    HStack(spacing: DS.Spacing.md) {
                        BookshelfBookCover(
                            title: nil,
                            color: coverTint,
                            width: 40,
                            height: 54,
                            cornerRadius: DS.Radius.xs,
                            spineWidth: 5
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: book.title)
                                .font(.system(.headline, design: .serif).weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let index = currentIndex, !book.chapterTitles.isEmpty {
                                let title = book.chapterTitles[index]
                                Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title) · 共 \(book.chapterTitles.count) 节")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text("尚未开始阅读 · 共 \(book.chapterTitles.count) 节")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            ProgressView(value: progress)
                                .tint(coverTint)
                                .frame(maxWidth: 260)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))

                PadBookEllipsisMenu(book: book, savedChapter: savedChapter, callbacks: callbacks)
            }
        }
    }
}

private struct PadBookCardShell<Content: View>: View {
    let book: BookVolume
    let savedChapter: Int?
    let callbacks: PadBookCardCallbacks
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(DS.Spacing.md)
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
            .contextMenu {
                PadBookActionMenuItems(book: book, savedChapter: savedChapter, callbacks: callbacks)
            }
            .onDrag { makeBookDragProvider(for: book) }
    }

    private func makeBookDragProvider(for book: BookVolume) -> NSItemProvider {
        let provider = NSItemProvider()
        if UIApplication.shared.supportsMultipleScenes {
            let activity = WorkspaceNavigation.makeSceneActivity(bookVolumeID: book.id, title: book.title)
            provider.registerObject(activity, visibility: .all)
        }
        if let url = URL(string: "iosbox://book/\(book.id.uuidString)") {
            provider.registerObject(url as NSURL, visibility: .ownProcess)
        }
        return provider
    }
}

private struct PadBookEllipsisMenu: View {
    let book: BookVolume
    let savedChapter: Int?
    let callbacks: PadBookCardCallbacks

    var body: some View {
        Menu {
            PadBookActionMenuItems(book: book, savedChapter: savedChapter, callbacks: callbacks)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                .background(DS.Surface.subtle, in: Circle())
                .contentShape(Circle())
        }
        .hoverEffect(.highlight)
        .accessibilityLabel(Text("《\(book.title)》的书籍操作"))
    }
}

private struct PadBookActionMenuItems: View {
    let book: BookVolume
    let savedChapter: Int?
    let callbacks: PadBookCardCallbacks

    var body: some View {
        Button { callbacks.onStartReading(book) } label: {
            Label(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"), systemImage: "book")
        }
        if UIApplication.shared.supportsMultipleScenes {
            Button {
                callbacks.onOpenDetachedReader(book, savedChapter)
            } label: {
                Label("在新窗口中打开阅读", systemImage: "uiwindow.split.2x1")
            }
        }
        Button { callbacks.onNewDiscussion(book) } label: {
            Label("新开讨论", systemImage: "square.and.pencil")
        }
        Button {
            callbacks.onCreateBookFriend(book)
        } label: {
            Label("创建角色", systemImage: "person.badge.plus")
        }
        Divider()
        Button(role: .destructive) {
            callbacks.onRemoveBook(book)
        } label: {
            Label("从书架移除", systemImage: "trash")
        }
    }
}
