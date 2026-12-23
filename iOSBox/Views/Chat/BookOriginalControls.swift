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
    @Binding var showBookSearch: Bool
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
                    Button { showBookSearch = true } label: { Label("本书内查找", systemImage: "magnifyingglass") }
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
        Button {
            showBookSearch = true
        } label: {
            Image(systemName: "magnifyingglass")
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("本书内查找")
        .accessibilityIdentifier("reading.search")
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

struct BookReaderSearchSheet: View {
    let volumeID: UUID
    let bookTitle: String
    let chapters: [BookChapterMeta]
    let throughChapter: Int?
    let onSelectMatch: (BookInTextSearch.Match) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var result = BookInTextSearch.SearchResult.empty
    @State private var isSearching = false
    @FocusState private var queryFocused: Bool

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .accessibilityHidden(true)
                    TextField("搜索本书正文", text: $query,
                              prompt: Text("搜索本书正文").foregroundColor(DS.Surface.inputHint))
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($queryFocused)
                        .accessibilityIdentifier("reading.search.field")
                    if isSearching {
                        ProgressView().controlSize(.small)
                    } else if !query.isEmpty {
                        Button {
                            query = ""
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
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.vertical, DS.Spacing.sm)

                if let throughChapter {
                    Text("当前搜索范围受阅读进度限制，仅检索前 \(throughChapter + 1) 节。")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DS.Spacing.lg)
                        .padding(.bottom, DS.Spacing.xs)
                }

                Divider()

                if trimmedQuery.isEmpty {
                    ContentUnavailableView {
                        Label("本书内查找", systemImage: "magnifyingglass")
                    } description: {
                        Text("输入关键词在当前书籍正文中查找，点按结果直接定位原文。")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !isSearching && result.matches.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的正文内容", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text("请尝试更换其他关键词。")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !result.matches.isEmpty {
                            Section {
                                ForEach(result.matches) { match in
                                    Button {
                                        AppPreferences.shared.triggerSelectionHaptic()
                                        onSelectMatch(match)
                                        dismiss()
                                    } label: {
                                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                            Text(verbatim: "\(match.chapterIndex + 1). \(match.chapterTitle)")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(DS.Surface.inkSecondary)
                                                .lineLimit(1)
                                            highlightedSnippet(for: match)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(3)
                                                .multilineTextAlignment(.leading)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(DS.Surface.card)
                                    .accessibilityIdentifier("reading.search.match.\(match.id)")
                                }
                            } header: {
                                Text(result.truncated
                                     ? String(localized: "已显示前 \(result.matches.count) 处匹配")
                                     : String(localized: "找到 \(result.matches.count) 处匹配"))
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(DS.Surface.grouped)
                }
            }
            .background(DS.Surface.canvas)
            .navigationTitle("本书内查找")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { queryFocused = true }
            .task(id: trimmedQuery) {
                let activeQuery = trimmedQuery
                guard !activeQuery.isEmpty else {
                    result = .empty
                    isSearching = false
                    return
                }
                result = .empty
                isSearching = true
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard !Task.isCancelled else { return }
                let chaptersSnapshot = chapters
                let targetVolumeID = volumeID
                let title = bookTitle
                let limit = throughChapter
                let worker = Task.detached(priority: .userInitiated) {
                    try BookInTextSearch.search(
                        query: activeQuery,
                        volumeID: targetVolumeID,
                        bookTitle: title,
                        manifest: chaptersSnapshot,
                        throughChapter: limit
                    )
                }
                do {
                    let found = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    guard !Task.isCancelled else { return }
                    result = found
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { result = .empty }
                }
                if !Task.isCancelled { isSearching = false }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func highlightedSnippet(for match: BookInTextSearch.Match) -> Text {
        var attributed = AttributedString()
        if !match.before.isEmpty {
            attributed += AttributedString(match.before)
        }
        var hit = AttributedString(match.matched)
        hit.foregroundColor = theme.readableText
        hit.inlinePresentationIntent = .stronglyEmphasized
        attributed += hit
        if !match.after.isEmpty {
            attributed += AttributedString(match.after)
        }
        return Text(attributed)
    }
}

struct ReadingParagraphNotesBundle: Identifiable {
    let id = UUID()
    let notes: [ReadingAnnotation.Snapshot]
}

struct ReadingParagraphNotesSheet: View {
    let bundle: ReadingParagraphNotesBundle
    let onEdit: (ReadingAnnotation.Snapshot) -> Void
    let onQuote: (ReadingCitation) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(bundle.notes) { entry in
                    Section {
                        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                            Text(verbatim: entry.excerpt)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                            if !entry.note.isEmpty {
                                Text(verbatim: entry.note)
                                    .font(.subheadline)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                    .padding(DS.Spacing.sm)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: DS.Spacing.md) {
                                Button {
                                    onEdit(entry)
                                } label: {
                                    Label("编辑批注", systemImage: "pencil")
                                        .font(.subheadline.weight(.medium))
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                }
                                Spacer()
                                Button {
                                    onQuote(entry.citation)
                                } label: {
                                    Label("引用追问", systemImage: "quote.opening")
                                        .font(.subheadline.weight(.medium))
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    } header: {
                        Text(verbatim: entry.chapterTitle)
                    }
                    .listRowBackground(DS.Surface.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("段落批注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
