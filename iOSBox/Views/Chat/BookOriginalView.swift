import SwiftData
import SwiftUI

struct BookOriginalView: View {
    let volumeID: UUID
    let throughChapter: Int?
    let companionID: UUID?
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var savedState: ShelfReadingState?
    @Binding var request: ReadingRequest?
    @Binding var place: BookReadingPlace
    let openShelf: (() -> Void)?
    let showsInlineFollowUp: Bool
    let onPopOutToWindow: (() -> Void)?
    let onOpenCompanion: (() -> Void)?
    let onCaptureImage: ((MessageAttachment) -> Void)?
    let quote: (ReadingCitation) -> Void

    @Query private var books: [BookVolume]
    @Query private var annotations: [ReadingAnnotation]
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var showOriginalPDFMode = false
    @ScaledMetric(relativeTo: .body) private var readingSize: CGFloat = 25
    @AppStorage("iosbox.reader.fontDelta") private var readerFontDelta: Double = 0
    @AppStorage("iosbox.reader.lineSpacing") private var readerLineSpacing: Double = 8
    @AppStorage("iosbox.reader.narrowColumn") private var readerNarrowColumn = true
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showNotes = false
    @State private var showTypographyPopover = false
    @State private var showChaptersPopover = false
    @State private var chapterSearchQuery = ""
    @State private var noteDraft: ReadingNoteDraft?
    @State private var selectionDraft: ReadingNoteDraft?
    @State private var loadedManifest: Data?
    @State private var chapters: [BookChapterMeta] = []
    @State private var page: BookReadingPage?
    @State private var error: String?
    @State private var scrollID: Int?
    @State private var scrollRevision = 0
    @State private var restoring = false

    init(volumeID: UUID, throughChapter: Int?, request: Binding<ReadingRequest?>,
         place: Binding<BookReadingPlace>, companionID: UUID? = nil, showsInlineFollowUp: Bool = false,
         openShelf: (() -> Void)?,
         onPopOutToWindow: (() -> Void)? = nil,
         onOpenCompanion: (() -> Void)? = nil,
         onCaptureImage: ((MessageAttachment) -> Void)? = nil,
         quote: @escaping (ReadingCitation) -> Void) {
        self.volumeID = volumeID
        self.throughChapter = throughChapter
        self.companionID = companionID
        _request = request
        _place = place
        self.openShelf = openShelf
        self.showsInlineFollowUp = showsInlineFollowUp
        self.onPopOutToWindow = onPopOutToWindow
        self.onOpenCompanion = onOpenCompanion
        self.onCaptureImage = onCaptureImage
        self.quote = quote
        _books = Query(filter: #Predicate<BookVolume> { $0.id == volumeID })
        _annotations = Query(filter: #Predicate<ReadingAnnotation> { $0.volumeID == volumeID })
    }

    private struct LoadKey: Equatable {
        let available: Bool
        let throughChapter: Int?
        let manifest: Data?
        let requestID: UUID?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let book = books.first {
                HStack {
                    if let openShelf {
                        Button(action: openShelf) { Label("书架", systemImage: "book") }
                            .frame(minHeight: 44)
                            .hoverEffect(.highlight)
                            .accessibilityIdentifier("reading.bookshelf")
                    } else if let onOpenCompanion {
                        HStack(spacing: DS.Spacing.sm) {
                            Label(book.title, systemImage: "book.pages")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Button(action: onOpenCompanion) {
                                Label("伴读对话", systemImage: "bubble.left.and.bubble.right")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, DS.Spacing.sm)
                                    .padding(.vertical, 6)
                                    .background(DS.Surface.neutralChipFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("readerWindow.openCompanion")
                        }
                    } else {
                        if page == nil {
                            Label(book.title, systemImage: "book.pages").lineLimit(1)
                        } else {
                            Image(systemName: "book.pages").accessibilityHidden(true)
                        }
                    }
                    Spacer()
                    if BookPDFSourceStore.shared.hasOriginalPDF(for: volumeID) {
                        Button {
                            showOriginalPDFMode.toggle()
                        } label: {
                            Label(
                                showOriginalPDFMode ? String(localized: "文本") : String(localized: "原版 PDF"),
                                systemImage: showOriginalPDFMode ? "doc.plaintext" : "doc.richtext"
                            )
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DS.Surface.neutralChipFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("reading.togglePDFMode")
                    }
                    if let onPopOutToWindow, widthClass == .regular, UIApplication.shared.supportsMultipleScenes {
                        Button(action: onPopOutToWindow) {
                            Image(systemName: "uiwindow.split.2x1")
                                .frame(minWidth: 44, minHeight: 48)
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
                        Image(systemName: "textformat.size")
                            .frame(minWidth: 44, minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("排版设置")
                    .accessibilityIdentifier("reading.typography")
                    .popover(isPresented: $showTypographyPopover, arrowEdge: .top) {
                        readerTypographyPopover
                    }
                    Button { showNotes = true } label: {
                        Label("阅读笔记", systemImage: "note.text")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 48, minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("reading.notes")
                    if !chapters.isEmpty {
                        if chapters.count > 8 {
                            Button {
                                chapterSearchQuery = ""
                                showChaptersPopover = true
                            } label: {
                                Label("章节", systemImage: "list.bullet")
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .hoverEffect(.highlight)
                            .accessibilityIdentifier("reading.chapters")
                            .popover(isPresented: $showChaptersPopover, arrowEdge: .top) {
                                searchableChaptersPopover
                            }
                        } else {
                            Menu {
                                Picker("章节", selection: Binding(get: { page?.chapterIndex ?? 0 },
                                                               set: { request = ReadingRequest(chapter: $0) })) {
                                    ForEach(chapters.indices, id: \.self) { i in Text(verbatim: chapters[i].title).tag(i) }
                                }
                            } label: { Label("章节", systemImage: "list.bullet") }
                            .hoverEffect(.highlight)
                            .accessibilityIdentifier("reading.chapters")
                        }
                    }
                }
                .font(.subheadline.weight(.medium)).padding(.horizontal, 20).frame(minHeight: 48)
                if let page, chapters.indices.contains(page.chapterIndex) {
                    Text(verbatim: "\(book.title) · \(chapters[page.chapterIndex].title)")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.bottom, 8)
                        .accessibilityIdentifier("reading.location")
                }
                Divider()
            }
            if showOriginalPDFMode, BookPDFSourceStore.shared.hasOriginalPDF(for: volumeID), let book = books.first {
                NativePDFReaderView(
                    pdfURL: BookPDFSourceStore.shared.fileURL(for: volumeID),
                    bookTitle: book.title,
                    throughChapter: throughChapter,
                    currentPageIndex: Binding(
                        get: { page?.chapterIndex ?? place.chapter },
                        set: { newPage in
                            if page?.chapterIndex != newPage {
                                request = ReadingRequest(chapter: newPage)
                            }
                        }
                    ),
                    onCaptureImage: onCaptureImage
                )
            } else if let error {
                ContentUnavailableView { Label("无法打开原文", systemImage: "book.closed") }
                    description: {
                        VStack(spacing: 12) {
                            Text(verbatim: error)
                            if let savedExcerpt { Text(verbatim: savedExcerpt).textSelection(.enabled) }
                        }
                    }
            } else if let page, chapters.indices.contains(page.chapterIndex) {
                let followUpParagraph = showsInlineFollowUp ? page.paragraphs.last(where: { $0.highlight != nil })?.id : nil
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            Text(verbatim: chapters[page.chapterIndex].title)
                                .font(.system(.largeTitle, design: .serif).weight(.bold))
                                .accessibilityAddTraits(.isHeader)
                                .id("reading.chapterStart")
                            if request?.citation != nil, !page.located {
                                Text("无法在当前阅读范围内定位这段引文。").font(.footnote).foregroundStyle(.secondary)
                                if let savedExcerpt { Text(verbatim: savedExcerpt).font(.callout).textSelection(.enabled) }
                            }
                            if let first = page.paragraphs.first, first.id > 0 {
                                Button("上一页") { request = ReadingRequest(chapter: page.chapterIndex, paragraph: first.id - BookReadingPage.pageSize) }
                            }
                            if page.paragraphs.isEmpty, let job = ocrQueue.activeJobs[volumeID], case .running = job.status {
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
                                        .foregroundStyle(.secondary)
                                }
                                .padding(DS.Spacing.md)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                        .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                                )
                            }
                            ForEach(page.paragraphs) { paragraph in
                                VStack(alignment: .leading, spacing: 4) {
                                    paragraphText(paragraph, chapter: page.chapterIndex)
                                    if paragraph.id == followUpParagraph, let citation = request?.citation {
                                        Button { quote(citation) } label: {
                                            Label("引用并追问", systemImage: "text.quote")
                                                .font(.subheadline.weight(.medium))
                                                .frame(minHeight: DS.TouchTarget.minimum)
                                        }
                                        .accessibilityIdentifier("reading.quote")
                                    }
                                }
                                .id(paragraph.id)
                            }
                            if page.hasMoreParagraphs, let last = page.paragraphs.last {
                                Button("下一页") { request = ReadingRequest(chapter: page.chapterIndex, paragraph: last.id + 1) }
                            } else { chapterFooter(at: page.chapterIndex) }
                        }
                        .scrollTargetLayout()
                        .frame(maxWidth: widthClass == .regular && readerNarrowColumn ? 720 : .infinity, alignment: .leading)
                        .padding(widthClass == .regular ? 36 : 20)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollPosition(id: $scrollID, anchor: .top)
                    .onChange(of: scrollID) { _, id in
                        if !restoring, let id, place.volumeID == volumeID { place.paragraph = id }
                    }
                    .task(id: scrollRevision) {
                        let target = place.paragraph ?? 0
                        await Task.yield()
                        if target > 0 || page.located {
                            proxy.scrollTo(target, anchor: .top)
                        } else {
                            proxy.scrollTo("reading.chapterStart", anchor: .top)
                        }
                        restoring = false
                    }
                }
                if !showsInlineFollowUp, page.located, let citation = request?.citation {
                    Button { quote(citation) } label: {
                        Label("就这段提问", systemImage: "text.quote").frame(minHeight: 44)
                    }
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("reading.quote")
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Surface.canvas)
        .background {
            if widthClass == .regular {
                HStack(spacing: 0) {
                    Button("增大字号") {
                        readerFontDelta = min(8, min(max(readerFontDelta, -4), 8) + 1)
                    }
                    .keyboardShortcut("+", modifiers: .command)

                    Button("减小字号") {
                        readerFontDelta = max(-4, min(max(readerFontDelta, -4), 8) - 1)
                    }
                    .keyboardShortcut("-", modifiers: .command)

                    Button("重置字号") {
                        readerFontDelta = 0
                    }
                    .keyboardShortcut("0", modifiers: .command)

                    Button("上一章") {
                        if let current = page?.chapterIndex, current > 0 {
                            request = ReadingRequest(chapter: current - 1)
                        }
                    }
                    .keyboardShortcut("[", modifiers: .command)

                    Button("下一章") {
                        if let current = page?.chapterIndex, current + 1 < chapters.count {
                            request = ReadingRequest(chapter: current + 1)
                        }
                    }
                    .keyboardShortcut("]", modifiers: .command)
                }
                .opacity(0.001)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .sheet(item: $noteDraft) { ReadingNoteEditor(draft: $0) }
        .sheet(item: $selectionDraft) { draft in
            ReadingPassageSelection(source: draft.citation, onQuote: { selectedCitation in
                selectionDraft = nil
                quote(selectedCitation)
            })
        }
        .sheet(isPresented: $showNotes) {
            NavigationStack {
                ReadingNotesView(volumeID: volumeID, throughChapter: throughChapter) { citation in
                    request = ReadingRequest(chapter: citation.chapterIndex, citation: citation)
                    showNotes = false
                }
            }
        }
        .onChange(of: place.paragraph) { _, _ in recordPosition() }
        .onChange(of: place.chapter) { _, _ in recordPosition() }
        .onDisappear { flushPosition() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { flushPosition() } }
        .task(id: LoadKey(available: !books.isEmpty, throughChapter: throughChapter, manifest: books.first?.chapterManifestData, requestID: request?.id)) { await load() }
    }

    private var readerTypographyPopover: some View {
        let clampedDelta = min(max(readerFontDelta, -4), 8)
        let clampedSpacing = min(max(readerLineSpacing, 4), 16)
        let isDefault = clampedDelta == 0 && clampedSpacing == 8 && readerNarrowColumn

        return VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack {
                Text("排版设置")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if clampedDelta != 0 {
                    Text(String(format: "%+.0f pt", clampedDelta))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text("字号")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: DS.Spacing.xs) {
                    Button {
                        readerFontDelta = max(-4, clampedDelta - 1)
                    } label: {
                        Text(verbatim: "A−")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(clampedDelta <= -4)
                    .opacity(clampedDelta <= -4 ? 0.45 : 1)
                    .accessibilityLabel("减小字号")

                    Button {
                        readerFontDelta = 0
                        readerLineSpacing = 8
                        readerNarrowColumn = true
                    } label: {
                        Text("重置")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(isDefault)
                    .opacity(isDefault ? 0.45 : 1)

                    Button {
                        readerFontDelta = min(8, clampedDelta + 1)
                    } label: {
                        Text(verbatim: "A+")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(clampedDelta >= 8)
                    .opacity(clampedDelta >= 8 ? 0.45 : 1)
                    .accessibilityLabel("增大字号")
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack {
                    Text("行距")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "\(Int(clampedSpacing)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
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

    private var searchableChaptersPopover: some View {
        let trimmed = chapterSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredIndices = chapters.indices.filter { idx in
            guard !trimmed.isEmpty else { return true }
            return chapters[idx].title.localizedStandardContains(trimmed)
                || "\(idx + 1)".contains(trimmed)
        }
        let currentIdx = page?.chapterIndex ?? 0

        return VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                TextField("搜索章节", text: $chapterSearchQuery)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                if !chapterSearchQuery.isEmpty {
                    Button {
                        chapterSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, 9)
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
                                    request = ReadingRequest(chapter: idx)
                                    showChaptersPopover = false
                                } label: {
                                    HStack(spacing: DS.Spacing.sm) {
                                        Text(verbatim: "\(idx + 1).")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 26, alignment: .trailing)

                                        Text(verbatim: chapters[idx].title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)

                                        Spacer(minLength: 4)

                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color.accentColor)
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

    private func paragraphText(_ paragraph: BookReadingPage.Paragraph, chapter: Int) -> some View {
        let clampedDelta = min(max(readerFontDelta, -4), 8)
        let clampedSpacing = min(max(readerLineSpacing, 4), 16)
        let baseReadingSize: CGFloat = widthClass == .regular ? readingSize : max(17, readingSize - 4)
        let effectiveSize = max(15, baseReadingSize + CGFloat(clampedDelta))
        return Text(formatted(paragraph, chapter: chapter))
            .font(.system(size: effectiveSize, design: .serif))
            .lineSpacing(CGFloat(clampedSpacing))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if let citation = source(for: paragraph, chapter: chapter) {
                    Button("引用这段") { quote(citation) }
                    Button("摘录与批注") { noteDraft = ReadingNoteDraft(citation: citation) }
                    Button("选择文本") { selectionDraft = ReadingNoteDraft(citation: citation) }
                }
            }
            .onDrag {
                if let citation = source(for: paragraph, chapter: chapter) {
                    return CrossWindowDragPayload.readingCitation(citation).makeItemProvider()
                }
                return NSItemProvider(object: paragraph.text as NSString)
            }
            .accessibilityIdentifier(paragraph.highlight == nil ? "reading.paragraph.\(paragraph.id)" : "reading.highlight")
    }

    private func source(for paragraph: BookReadingPage.Paragraph, chapter: Int) -> ReadingCitation? {
        guard let book = books.first, chapters.indices.contains(chapter) else { return nil }
        return ReadingCitation(KnowledgePassage(id: 1, volumeID: book.id, documentTitle: book.title,
            sectionTitle: chapters[chapter].title, excerpt: paragraph.text,
            chapterIndex: chapter, utf16Offset: paragraph.utf16Offset))
    }

    private func chapterFooter(at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text("第 \(index + 1) / \(chapters.count) 章")
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityIdentifier("reading.progress")
            let prev = index - 1
            let next = index + 1
            if chapters.indices.contains(prev) {
                Button {
                    request = ReadingRequest(chapter: prev)
                } label: {
                    HStack {
                        Image(systemName: "chevron.backward").accessibilityHidden(true)
                        Text("上一章 · \(chapters[prev].title)").multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("reading.previousChapter")
            }
            if chapters.indices.contains(next) {
                Button {
                    request = ReadingRequest(chapter: next)
                } label: {
                    HStack {
                        Text("下一章 · \(chapters[next].title)").multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.forward").accessibilityHidden(true)
                    }
                    .font(.headline)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("reading.nextChapter")
            }
        }
        .padding(.top, 8)
    }

    private var savedExcerpt: String? {
        guard let source = request?.citation else { return nil }
        if let throughChapter {
            guard let chapter = source.chapterIndex, chapter >= 0, chapter <= throughChapter else { return nil }
        }
        return source.excerpt
    }

    private func recordPosition() {
        guard let savedState, throughChapter == nil,
              place.volumeID == volumeID, let paragraph = place.paragraph else { return }
        if let companionID, savedState.conversationID != companionID { return }
        savedState.setPosition(chapter: place.chapter, paragraph: paragraph)
    }

    private func flushPosition() {
        recordPosition()
        guard savedState?.hasChanges == true else { return }
        do { try context.save() } catch { self.error = error.localizedDescription }
    }

    private func load() async {
        guard let book = books.first else {
            chapters = []; page = nil; error = BookImportError.unavailable.localizedDescription
            return
        }
        do {
            let source = book.chapterManifestData
            let refreshingPages = !chapters.isEmpty && loadedManifest != source
            let manifest = book.chapterManifest
            if let throughChapter {
                guard manifest.indices.contains(throughChapter) else { throw BookImportError.invalidBook }
                chapters = Array(manifest.prefix(throughChapter + 1))
            } else {
                chapters = manifest
            }
            loadedManifest = source
            if throughChapter == nil, savedState == nil {
                savedState = try BookLibrary.readingState(for: book, companionID: companionID, in: context)
                if place.volumeID != volumeID, request == nil, let state = savedState {
                    place = BookReadingPlace(volumeID: volumeID, chapter: state.chapter, paragraph: state.paragraph)
                }
            }
            let sameBook = place.volumeID == volumeID
            let newRequest = request != nil && (!sameBook || place.lastRequest != request?.id)
            let activeRequest = refreshingPages && !newRequest ? nil : request
            let preferred = activeRequest?.chapter ?? (sameBook ? place.chapter : 0)
            let savedParagraph = sameBook ? place.paragraph : 0
            let allowed = chapters, citation = activeRequest?.citation
            let requestedParagraph = newRequest ? (request?.paragraph ?? 0) : (savedParagraph ?? 0)
            let loader = Task.detached(priority: .userInitiated) {
                try BookReadingPage.make(manifest: allowed, preferred: preferred, citation: citation, paragraph: requestedParagraph)
            }
            let result = try await withTaskCancellationHandler {
                try await loader.value
            } onCancel: {
                loader.cancel()
            }
            try Task.checkCancellation()
            restoring = true
            let matched = result.paragraphs.first { $0.highlight != nil }?.id
            place = BookReadingPlace(volumeID: volumeID, chapter: result.chapterIndex,
                                     paragraph: result.clampedParagraph(newRequest ? (matched ?? requestedParagraph) : savedParagraph), lastRequest: request?.id)
            error = nil
            page = result
            scrollRevision += 1
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            page = nil
        }
    }

    private func formatted(_ paragraph: BookReadingPage.Paragraph, chapter: Int) -> AttributedString {
        var text = AttributedString(paragraph.text)
        let chapterNotes = annotations.filter { $0.chapterIndex == chapter }
        for note in chapterNotes {
            guard !note.excerpt.isEmpty,
                  let range = paragraph.text.range(of: note.excerpt),
                  let start = AttributedString.Index(range.lowerBound, within: text),
                  let end = AttributedString.Index(range.upperBound, within: text) else { continue }
            text[start..<end].backgroundColor = DS.AccentTheme.teal.tintColor.opacity(scheme == .dark ? 0.28 : 0.16)
            text[start..<end].underlineStyle = .single
        }
        if let highlight = paragraph.highlight, let range = Range(highlight, in: paragraph.text),
           let start = AttributedString.Index(range.lowerBound, within: text), let end = AttributedString.Index(range.upperBound, within: text) {
            text[start..<end].backgroundColor = .orange.opacity(scheme == .dark ? 0.46 : 0.24)
            if paragraph.endsCitation, let number = request?.citation?.number {
                var marker = AttributedString(" [\(number)]")
                marker.font = .caption.weight(.semibold)
                marker.foregroundColor = DS.AccentTheme.amber.readableText
                text.insert(marker, at: end)
            }
        }
        return text
    }
}

struct ReadingCitationButton: View {
    let citation: ReadingCitation
    let open: (ReadingCitation) -> Void

    var body: some View {
        Button { open(citation) } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(citation.documentTitle) · \(citation.chapter) [\(citation.number)]").lineLimit(2)
                    Text(verbatim: citation.excerpt).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward").font(.caption2)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(DS.AccentTheme.amber.readableText)
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
            .background(DS.AccentTheme.amber.softFill, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reading.citation.\(citation.number)")
    }
}
