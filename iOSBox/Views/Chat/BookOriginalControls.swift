import SwiftUI
import FuguePersistence

struct BookReaderHeaderBar: View {
    @Environment(\.padSpaceNavigationControl) private var navigation
    let bookTitle: String
    let hasOriginalPDF: Bool
    let hasPage: Bool
    let currentChapterIndex: Int?
    let currentChapterTitle: String?
    let currentParagraph: Int?
    let chapters: [BookChapterMeta]
    let widthClass: UserInterfaceSizeClass?
    let typeSize: DynamicTypeSize
    @Binding var showOriginalPDFMode: Bool
    @Binding var showTypographyPopover: Bool
    @Binding var showChaptersPopover: Bool
    @Binding var showNotes: Bool
    @Binding var chapterSearchQuery: String
    @Binding var readerFontDelta: Double
    @Binding var readerLineSpacing: Double
    @Binding var readerNarrowColumn: Bool
    let openShelf: (() -> Void)?
    let onOpenCompanion: (() -> Void)?
    let onPopOutToWindow: (() -> Void)?
    var readingLayoutControl: AnyView?
    let onSelectChapter: @MainActor @Sendable (Int) -> Void

    var body: some View {
        HStack {
            if let openShelf {
                Button(action: openShelf) { Label("书架", systemImage: "book") }
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("reading.bookshelf")
            } else if let onOpenCompanion {
                HStack(spacing: DS.Spacing.sm) {
                    Label(bookTitle, systemImage: "book.pages")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Button(action: onOpenCompanion) {
                        Label("伴读对话", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.vertical, DS.Spacing.xs)
                            .background(DS.Surface.neutralChipFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .accessibilityIdentifier("readerWindow.openCompanion")
                }
            } else {
                if !hasPage {
                    Label(bookTitle, systemImage: "book.pages").lineLimit(1)
                } else {
                    Image(systemName: "book.pages").accessibilityHidden(true)
                }
            }
            Spacer()
            if hasOriginalPDF {
                Button {
                    showOriginalPDFMode.toggle()
                } label: {
                    Label(
                        showOriginalPDFMode ? String(localized: "文本") : String(localized: "原版 PDF"),
                        systemImage: showOriginalPDFMode ? "doc.plaintext" : "doc.richtext"
                    )
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(DS.Surface.neutralChipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .frame(minHeight: DS.TouchTarget.minimum)
                .accessibilityIdentifier("reading.togglePDFMode")
            }
            if let readingLayoutControl { readingLayoutControl }
            if readingLayoutControl != nil && navigation?.readingFocus.wrappedValue == true {
                Menu {
                    Button { showTypographyPopover = true } label: { Label("排版设置", systemImage: "paragraphsign") }
                    Button { showNotes = true } label: { Label("阅读笔记", systemImage: "note.text") }
                    if let onPopOutToWindow, UIApplication.shared.supportsMultipleScenes {
                        Button(action: onPopOutToWindow) { Label("弹出到独立窗口", systemImage: "uiwindow.split.2x1") }
                    }
                } label: {
                    Label("更多操作", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: DS.TouchTarget.minimum, minHeight: 48)
                }
                .accessibilityIdentifier("reading.focus.tools")
                .popover(isPresented: $showTypographyPopover, arrowEdge: .top) { typographySettings }
            } else {
                standardReaderTools
            }
            chapterControl
        }
        .font(.subheadline.weight(.medium)).padding(.horizontal, DS.Spacing.xl).frame(minHeight: 48)
        if let currentChapterTitle {
            Text(verbatim: "\(bookTitle) · \(currentChapterTitle)")
                .font(.footnote.weight(.medium))
                .foregroundStyle(DS.Surface.inkSecondary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DS.Spacing.xl).padding(.bottom, DS.Spacing.sm)
                .accessibilityIdentifier("reading.location")
                .accessibilityValue(currentParagraph.map { Text("第 \($0 + 1) 段") } ?? Text(verbatim: ""))
        }
        Divider()
    }

    private var typographySettings: some View {
        BookReaderTypographyPopover(readerFontDelta: $readerFontDelta,
                                    readerLineSpacing: $readerLineSpacing,
                                    readerNarrowColumn: $readerNarrowColumn)
    }

    @ViewBuilder private var standardReaderTools: some View {
        if let onPopOutToWindow, widthClass == .regular, UIApplication.shared.supportsMultipleScenes {
            Button(action: onPopOutToWindow) {
                Image(systemName: "uiwindow.split.2x1")
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("弹出到独立窗口")
            .accessibilityIdentifier("reading.popOutWindow")
        }
        Button {
            showTypographyPopover = true
        } label: {
            Image(systemName: "paragraphsign")
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("排版设置")
        .accessibilityIdentifier("reading.typography")
        .popover(isPresented: $showTypographyPopover, arrowEdge: .top) {
            typographySettings
        }
        Button { showNotes = true } label: {
            Label("阅读笔记", systemImage: "note.text")
                .labelStyle(.iconOnly)
                .frame(minWidth: 48, minHeight: 48)
                .contentShape(Rectangle())
        }
        .hoverEffect(.highlight)
        .accessibilityIdentifier("reading.notes")
    }

    @ViewBuilder private var chapterControl: some View {
        if !chapters.isEmpty {
            if chapters.count > 8 {
                Button {
                    chapterSearchQuery = ""
                    showChaptersPopover = true
                } label: {
                    Label("章节", systemImage: "list.bullet")
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("reading.chapters")
                .popover(isPresented: $showChaptersPopover, arrowEdge: .top) {
                    BookReaderChaptersPopover(
                        chapters: chapters,
                        currentIdx: currentChapterIndex ?? 0,
                        chapterSearchQuery: $chapterSearchQuery,
                        isPresented: $showChaptersPopover,
                        onSelectChapter: onSelectChapter
                    )
                }
            } else {
                Menu {
                    Picker("章节", selection: Binding(get: { currentChapterIndex ?? 0 }, set: onSelectChapter)) {
                        ForEach(chapters.indices, id: \.self) { i in Text(verbatim: chapters[i].title).tag(i) }
                    }
                } label: { Label("章节", systemImage: "list.bullet") }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("reading.chapters")
            }
        }
    }
}

struct BookReaderTypographyPopover: View {
    @Binding var readerFontDelta: Double
    @Binding var readerLineSpacing: Double
    @Binding var readerNarrowColumn: Bool

    private var clampedDelta: Double { min(max(readerFontDelta, -4), 8) }
    private var clampedSpacing: Double { min(max(readerLineSpacing, 4), 16) }

    var body: some View {
        let clampedDelta = self.clampedDelta
        let clampedSpacing = self.clampedSpacing
        let isDefault = clampedDelta == 0 && clampedSpacing == 8 && readerNarrowColumn

        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack {
                Text("排版设置")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if clampedDelta != 0 {
                    Text(String(format: "%+.0f pt", clampedDelta))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text("字号")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DS.Surface.inkSecondary)

                HStack(spacing: DS.Spacing.xs) {
                    typographyControlButton(disabled: clampedDelta <= -4) {
                        readerFontDelta = max(-4, clampedDelta - 1)
                    } label: {
                        Text(verbatim: "A−").font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("减小字号")

                    typographyControlButton(disabled: isDefault) {
                        readerFontDelta = 0
                        readerLineSpacing = 8
                        readerNarrowColumn = true
                    } label: {
                        Text("重置").font(.footnote.weight(.medium))
                    }

                    typographyControlButton(disabled: clampedDelta >= 8) {
                        readerFontDelta = min(8, clampedDelta + 1)
                    } label: {
                        Text(verbatim: "A+").font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("增大字号")
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack {
                    Text("行距")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DS.Surface.inkSecondary)
                    Spacer()
                    Text(verbatim: "\(Int(clampedSpacing)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
                Slider(value: $readerLineSpacing, in: 4...16, step: 2)
                    .accessibilityLabel("行距")
            }

            Divider()

            Toggle("居中适读栏宽", isOn: $readerNarrowColumn)
                .font(.subheadline)
        }
        .padding(DS.Spacing.lg)
        .frame(width: 292)
        .presentationCompactAdaptation(.popover)
    }

    private func typographyControlButton<Label: View>(
        disabled: Bool,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

struct BookReaderChaptersPopover: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let chapters: [BookChapterMeta]
    let currentIdx: Int
    @Binding var chapterSearchQuery: String
    @Binding var isPresented: Bool
    let onSelectChapter: @MainActor @Sendable (Int) -> Void

    var body: some View {
        let trimmed = chapterSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredIndices = chapters.indices.filter { idx in
            guard !trimmed.isEmpty else { return true }
            return chapters[idx].title.localizedStandardContains(trimmed)
                || "\(idx + 1)".contains(trimmed)
        }

        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .accessibilityHidden(true)
                TextField("搜索章节", text: $chapterSearchQuery,
                          prompt: Text("搜索章节").foregroundColor(DS.Surface.inputHint))
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                if !chapterSearchQuery.isEmpty {
                    Button {
                        chapterSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(DS.Surface.inkSecondary)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .frame(minHeight: DS.TouchTarget.minimum)
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            .padding(DS.Spacing.md)

            Divider()

            if filteredIndices.isEmpty {
                ContentUnavailableView.search(text: trimmed)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(filteredIndices, id: \.self) { idx in
                                let isCurrent = (idx == currentIdx)
                                Button {
                                    onSelectChapter(idx)
                                    isPresented = false
                                } label: {
                                    HStack(spacing: DS.Spacing.sm) {
                                        Text(verbatim: "\(idx + 1).")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(DS.Surface.inkSecondary)
                                            .frame(minWidth: 26, alignment: .trailing)

                                        Text(verbatim: chapters[idx].title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(.primary)
                                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                                            .multilineTextAlignment(.leading)

                                        Spacer(minLength: DS.Spacing.xxs)

                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color.accentColor)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .padding(.horizontal, DS.Spacing.md)
                                    .padding(.vertical, 9)
                                    .frame(minHeight: DS.TouchTarget.minimum)
                                    .background(
                                        isCurrent ? Color.accentColor.opacity(0.10) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                                .id(idx)
                            }
                        }
                        .padding(DS.Spacing.xs)
                    }
                    .onAppear {
                        if trimmed.isEmpty && chapters.indices.contains(currentIdx) {
                            proxy.scrollTo(currentIdx, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: 336, height: 420)
        .presentationCompactAdaptation(.popover)
    }
}

struct BookReaderOCRProgressCard: View {
    let job: PDFOCRJobProgress

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("本页正在后台识别文字中…")
                    .font(.subheadline.weight(.semibold))
            }
            ProgressView(value: job.fractionCompleted)
                .tint(AppPreferences.shared.accentTheme.tintColor)
            Text("后台渐进 OCR：\(job.completedPages)/\(job.totalPages) 页，识别完成后本页正文会自动出现。")
                .font(.caption)
                .foregroundStyle(DS.Surface.inkSecondary)
        }
        .padding(DS.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
        )
    }
}

struct ReadingCitationButton: View {
    let citation: ReadingCitation
    var status: String? = nil
    let open: (ReadingCitation) -> Void

    var body: some View {
        Button { open(citation) } label: {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "doc.text").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(verbatim: citation.excerpt)
                        .font(.subheadline)
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Text(verbatim: [status, "\(citation.documentTitle) · \(citation.chapter) [\(citation.number)]"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: DS.Spacing.xxs)
                Image(systemName: "chevron.forward").font(.caption2).accessibilityHidden(true)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(DS.AccentTheme.amber.readableText)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.xs)
            .frame(minHeight: DS.TouchTarget.minimum)
            .background(DS.AccentTheme.amber.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm))
        }
        .buttonStyle(.plain)
        .accessibilityHint("查看出处")
        .accessibilityIdentifier("reading.citation.\(citation.number)")
    }
}
