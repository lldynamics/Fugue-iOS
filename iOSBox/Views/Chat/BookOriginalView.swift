import SwiftData
import SwiftUI
import UIKit
import FugueCore
import FuguePersistence

struct BookReaderLayoutMetrics: Equatable {
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let baseReadingSize: CGFloat
    let usesCompactChapterTitle: Bool

    static func resolve(
        paneWidth: CGFloat,
        isRegularWidth: Bool,
        scaledReadingSize: CGFloat
    ) -> BookReaderLayoutMetrics {
        guard paneWidth > 0 else {
            return BookReaderLayoutMetrics(
                horizontalPadding: isRegularWidth ? 36 : 20,
                verticalPadding: isRegularWidth ? 36 : 20,
                baseReadingSize: isRegularWidth ? scaledReadingSize : max(17, scaledReadingSize - 4),
                usesCompactChapterTitle: !isRegularWidth
            )
        }
        if paneWidth >= 600 {
            return BookReaderLayoutMetrics(
                horizontalPadding: 36,
                verticalPadding: 32,
                baseReadingSize: scaledReadingSize,
                usesCompactChapterTitle: false
            )
        }
        if paneWidth >= 400 {
            return BookReaderLayoutMetrics(
                horizontalPadding: 22,
                verticalPadding: 22,
                baseReadingSize: max(19, scaledReadingSize - 4),
                usesCompactChapterTitle: true
            )
        }
        return BookReaderLayoutMetrics(
            horizontalPadding: 20,
            verticalPadding: 20,
            baseReadingSize: max(17, scaledReadingSize - 4),
            usesCompactChapterTitle: true
        )
    }
}

// During a single drag SwiftUI can ask for the same paragraph on every frame.
// The drop still refers to the first provider. Registering a new one each time
// can evict that first citation from the bounded local payload store.
@MainActor
final class ReadingParagraphDragSource {
    private var current: (citation: ReadingCitation, provider: NSItemProvider)?

    func itemProvider(for citation: ReadingCitation) -> NSItemProvider {
        if let current, current.citation == citation,
           CrossWindowDragPayload.hasLocalPayload(from: current.provider) {
            return current.provider
        }
        let provider = CrossWindowDragPayload.readingCitation(citation).makeItemProvider()
        current = (citation, provider)
        return provider
    }
}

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
    let readingLayoutControl: AnyView?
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
    @AppStorage("iosbox.reader.dismissedGestureHint") private var dismissedGestureHint = false
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var paragraphDragSource = ReadingParagraphDragSource()
    @State private var showNotes = false
    @State private var showBookSearch = false
    @State private var showTypographyPopover = false
    @State private var showChaptersPopover = false
    @State private var chapterSearchQuery = ""
    @State private var noteDraft: ReadingNoteDraft?
    @State private var inspectedNotes: ReadingParagraphNotesBundle?
    @State private var pendingNoteEdit: ReadingNoteDraft?
    @State private var pendingNoteQuote: ReadingCitation?
    @State private var selectionDraft: ReadingNoteDraft?
    @State private var readingFocus: DeepReadingFocus?
    @State private var practiceMaterial: LearningMaterial?
    @State private var loadedManifest: Data?
    @State private var chapters: [BookChapterMeta] = []
    @State private var page: BookReadingPage?
    @State private var error: String?
    @State private var scrollID: Int?
    @State private var scrollRevision = 0
    @State private var restoring = false
    @State private var readerWidth: CGFloat = 0

    init(volumeID: UUID, throughChapter: Int?, request: Binding<ReadingRequest?>,
         place: Binding<BookReadingPlace>, companionID: UUID? = nil, showsInlineFollowUp: Bool = false,
         openShelf: (() -> Void)?,
         onPopOutToWindow: (() -> Void)? = nil,
         onOpenCompanion: (() -> Void)? = nil,
         readingLayoutControl: AnyView? = nil,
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
        self.readingLayoutControl = readingLayoutControl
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
                let currentChapterTitle = page.flatMap { currentPage in
                    chapters.indices.contains(currentPage.chapterIndex) ? chapters[currentPage.chapterIndex].title : nil
                }
                BookReaderHeaderBar(
                    bookTitle: book.title,
                    hasOriginalPDF: BookPDFSourceStore.shared.hasOriginalPDF(for: volumeID),
                    hasPage: page != nil,
                    currentChapterIndex: page?.chapterIndex,
                    currentChapterTitle: currentChapterTitle,
                    currentParagraph: place.paragraph,
                    chapters: chapters,
                    widthClass: widthClass,
                    typeSize: typeSize,
                    showOriginalPDFMode: $showOriginalPDFMode,
                    showBookSearch: $showBookSearch,
                    showTypographyPopover: $showTypographyPopover,
                    showChaptersPopover: $showChaptersPopover,
                    showNotes: $showNotes,
                    chapterSearchQuery: $chapterSearchQuery,
                    readerFontDelta: $readerFontDelta,
                    readerLineSpacing: $readerLineSpacing,
                    readerNarrowColumn: $readerNarrowColumn,
                    openShelf: openShelf,
                    onOpenCompanion: onOpenCompanion,
                    onPopOutToWindow: onPopOutToWindow,
                    readingLayoutControl: readingLayoutControl,
                    onSelectChapter: { request = ReadingRequest(chapter: $0) }
                )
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
                let pinnedCitation = !showsInlineFollowUp && page.located ? request?.citation : nil
                let chapterNotes = annotations.filter { $0.chapterIndex == page.chapterIndex }
                let metrics = readerLayoutMetrics
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            chapterHeading(at: page.chapterIndex, compact: metrics.usesCompactChapterTitle)
                                .id("reading.chapterStart")
                            if !dismissedGestureHint && annotations.isEmpty && request?.citation == nil {
                                readingGestureHintBar
                            }
                            if request?.citation != nil, !page.located {
                                Text("无法在当前阅读范围内定位这段引文。").font(.footnote).foregroundStyle(.secondary)
                                if let savedExcerpt { Text(verbatim: savedExcerpt).font(.callout).textSelection(.enabled) }
                            }
                            if let first = page.paragraphs.first, first.id > 0 {
                                Button("上一页") { request = ReadingRequest(chapter: page.chapterIndex, paragraph: first.id - BookReadingPage.pageSize) }
                            }
                            if page.paragraphs.isEmpty, let job = ocrQueue.activeJobs[volumeID], case .running = job.status {
                                BookReaderOCRProgressCard(job: job)
                            }
                            ForEach(page.paragraphs) { paragraph in
                                let matchedNotes = Self.matchingNotes(for: paragraph, in: chapterNotes)
                                VStack(alignment: .leading, spacing: 4) {
                                    paragraphText(paragraph, chapter: page.chapterIndex, chapterNotes: chapterNotes)
                                    if !matchedNotes.isEmpty {
                                        paragraphNotesChip(matchedNotes, paragraphID: paragraph.id)
                                    }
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
                        .padding(.horizontal, metrics.horizontalPadding)
                        .padding(.vertical, metrics.verticalPadding)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollPosition(id: $scrollID, anchor: .top)
                    .accessibilityIdentifier("reading.text")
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
                if let citation = pinnedCitation {
                    Divider()
                        .padding(.top, DS.Spacing.sm)
                        .accessibilityHidden(true)
                    Button { quote(citation) } label: {
                        Label("就这段提问", systemImage: "text.quote")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .padding(.horizontal, metrics.horizontalPadding)
                    .padding(.bottom, DS.Spacing.xs)
                    .accessibilityIdentifier("reading.quote")
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { readerWidth = $0 }
        .background(DS.Surface.canvas)
        .background {
            if widthClass == .regular {
                HStack(spacing: 0) {
                    Button("增大字号") { readerFontDelta = min(8, clampedFontDelta + 1) }
                        .keyboardShortcut("+", modifiers: .command)
                    Button("减小字号") { readerFontDelta = max(-4, clampedFontDelta - 1) }
                        .keyboardShortcut("-", modifiers: .command)
                    Button("重置字号") { readerFontDelta = 0 }
                        .keyboardShortcut("0", modifiers: .command)
                    Button("上一章") { stepChapter(-1) }
                        .keyboardShortcut("[", modifiers: .command)
                    Button("下一章") { stepChapter(1) }
                        .keyboardShortcut("]", modifiers: .command)
                    Button("本书内查找") { showBookSearch = true }
                        .keyboardShortcut("f", modifiers: [.command, .option])
                }
                .opacity(0.001)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .sheet(item: $noteDraft) { ReadingNoteEditor(draft: $0) }
        .sheet(item: $readingFocus) { DeepReadingEditor(focus: $0, throughChapter: throughChapter) }
        .sheet(item: $practiceMaterial) { LearningMaterialSheet(material: $0) }
        .sheet(item: $selectionDraft) { draft in
            ReadingPassageSelection(source: draft.citation, throughChapter: throughChapter, onQuote: { selectedCitation in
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
        .sheet(isPresented: $showBookSearch) {
            if let book = books.first {
                BookReaderSearchSheet(
                    volumeID: book.id,
                    bookTitle: book.title,
                    chapters: chapters.isEmpty ? book.chapterManifest : chapters,
                    throughChapter: throughChapter
                ) { match in
                    showOriginalPDFMode = false
                    request = ReadingRequest(chapter: match.chapterIndex, citation: match.citation)
                }
            }
        }
        .sheet(item: $inspectedNotes, onDismiss: {
            if let draft = pendingNoteEdit {
                pendingNoteEdit = nil
                noteDraft = draft
            } else if let citation = pendingNoteQuote {
                pendingNoteQuote = nil
                quote(citation)
            }
        }) { bundle in
            ReadingParagraphNotesSheet(
                bundle: bundle,
                onEdit: { snapshot in
                    pendingNoteEdit = ReadingNoteDraft(citation: snapshot.citation, original: snapshot)
                    inspectedNotes = nil
                },
                onQuote: { citation in
                    pendingNoteQuote = citation
                    inspectedNotes = nil
                }
            )
        }
        .onChange(of: place.paragraph) { _, _ in recordPosition() }
        .onChange(of: place.chapter) { _, _ in recordPosition() }
        .onDisappear { flushPosition() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { flushPosition() } }
        .task(id: LoadKey(available: !books.isEmpty, throughChapter: throughChapter, manifest: books.first?.chapterManifestData, requestID: request?.id)) { await load() }
    }

    private var clampedFontDelta: Double { min(max(readerFontDelta, -4), 8) }
    private var clampedLineSpacing: Double { min(max(readerLineSpacing, 4), 16) }
    private var readerLayoutMetrics: BookReaderLayoutMetrics {
        BookReaderLayoutMetrics.resolve(
            paneWidth: readerWidth,
            isRegularWidth: widthClass == .regular,
            scaledReadingSize: readingSize
        )
    }

    private func stepChapter(_ delta: Int) {
        if let current = page?.chapterIndex, chapters.indices.contains(current + delta) {
            request = ReadingRequest(chapter: current + delta)
        }
    }

    private func chapterHeading(at chapter: Int, compact: Bool) -> some View {
        let title = Text(verbatim: chapters[chapter].title)
            .font(.system(compact ? .title : .largeTitle, design: .serif).weight(.bold))
            .accessibilityAddTraits(.isHeader)
        let action = Button {
            guard let book = books.first, chapters.indices.contains(chapter) else { return }
            readingFocus = DeepReadingFocus(volumeID: book.id, title: book.title, chapter: chapter, section: chapters[chapter].title)
        } label: {
            Label("本章导读", systemImage: "book.pages")
                .font(.subheadline.weight(.medium))
                .frame(minHeight: DS.TouchTarget.minimum)
        }
        .accessibilityIdentifier("reading.guide")
        return ViewThatFits(in: .horizontal) {
            HStack { title.fixedSize(); Spacer(); action.fixedSize() }
            VStack(alignment: .leading) { title; action }
        }
    }

    private func paragraphText(_ paragraph: BookReadingPage.Paragraph, chapter: Int, chapterNotes: [ReadingAnnotation]) -> some View {
        let effectiveSize = max(15, readerLayoutMetrics.baseReadingSize + CGFloat(clampedFontDelta))
        let citation = source(for: paragraph, chapter: chapter)
        let text = Text(formatted(paragraph, chapterNotes: chapterNotes))
            .font(.system(size: effectiveSize, design: .serif))
            .lineSpacing(CGFloat(clampedLineSpacing))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityIdentifier(paragraph.highlight == nil ? "reading.paragraph.\(paragraph.id)" : "reading.highlight")
        return paragraphWithMenu(text, citation: citation).onDrag {
            guard let citation else { return NSItemProvider(object: paragraph.text as NSString) }
            return paragraphDragSource.itemProvider(for: citation)
        }
    }

    @ViewBuilder
    private func paragraphWithMenu(_ text: some View, citation: ReadingCitation?) -> some View {
        if let citation {
            let actions: [ReadingParagraphAction] = [
                .init(title: "引用这段") { quote(citation) },
                .init(title: "摘录与批注") { noteDraft = ReadingNoteDraft(citation: citation) },
                .init(title: "选择文本") { selectionDraft = ReadingNoteDraft(citation: citation) },
                .init(title: "深度阅读") { readingFocus = DeepReadingFocus(selection: citation) },
                .init(title: "用这段练习") {
                    practiceMaterial = LearningMaterial(text: citation.excerpt, sourceTitle: citation.quoteHeading,
                                                        origin: .book(citation))
                }
            ]
            let buttons = ForEach(actions.indices, id: \.self) { index in
                Button(actions[index].title, action: actions[index].perform)
            }
            if #available(iOS 27.2, *), UIDevice.current.userInterfaceIdiom == .pad {
                PadReadingParagraph(content: text.accessibilityActions { buttons }, actions: actions)
            } else {
                text.contextMenu { buttons }
            }
        } else {
            text
        }
    }

    private func source(for paragraph: BookReadingPage.Paragraph, chapter: Int) -> ReadingCitation? {
        guard let book = books.first, chapters.indices.contains(chapter) else { return nil }
        return ReadingCitation(KnowledgePassage(id: 1, volumeID: book.id, documentTitle: book.title,
            sectionTitle: chapters[chapter].title, excerpt: paragraph.text,
            chapterIndex: chapter, utf16Offset: paragraph.utf16Offset))
    }

    private func chapterNavButton(targetIndex: Int, accessibilityID: String, @ViewBuilder label: () -> some View) -> some View {
        Button {
            request = ReadingRequest(chapter: targetIndex)
        } label: {
            HStack(content: label)
                .frame(minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(accessibilityID)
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
                chapterNavButton(targetIndex: prev, accessibilityID: "reading.previousChapter") {
                    Image(systemName: "chevron.backward").accessibilityHidden(true)
                    Text("上一章 · \(chapters[prev].title)").multilineTextAlignment(.leading)
                    Spacer()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            }
            if chapters.indices.contains(next) {
                chapterNavButton(targetIndex: next, accessibilityID: "reading.nextChapter") {
                    Text("下一章 · \(chapters[next].title)").multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName: "chevron.forward").accessibilityHidden(true)
                }
                .font(.headline)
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

    private var readingGestureHintBar: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "hand.tap")
                .font(.caption)
                .foregroundStyle(DS.Surface.inkSecondary)
                .accessibilityHidden(true)
            Text("长按任意段落可引用提问、摘录批注或深度阅读")
                .font(.caption)
                .foregroundStyle(DS.Surface.inkSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                dismissedGestureHint = true
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.trailing, DS.Spacing.xxs)
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .accessibilityIdentifier("reading.gestureHint")
    }

    static func matchingNotes(
        for paragraph: BookReadingPage.Paragraph,
        in chapterNotes: [ReadingAnnotation]
    ) -> [ReadingAnnotation.Snapshot] {
        let start = paragraph.utf16Offset
        let end = start + paragraph.text.utf16.count
        return chapterNotes.compactMap { note in
            guard !note.excerpt.isEmpty else { return nil }
            let offsetMatch = note.utf16Offset >= start && note.utf16Offset < end
            guard offsetMatch || paragraph.text.contains(note.excerpt) else { return nil }
            return note.snapshot
        }
    }

    private func paragraphNotesChip(
        _ notes: [ReadingAnnotation.Snapshot],
        paragraphID: Int
    ) -> some View {
        let primaryNoteText = notes.first(where: { !$0.note.isEmpty })?.note
        let labelText: String = {
            if let primaryNoteText {
                if notes.count > 1 {
                    return "\(primaryNoteText) · \(String(localized: "\(notes.count) 条批注"))"
                }
                return primaryNoteText
            }
            return notes.count > 1
                ? String(localized: "\(notes.count) 条批注")
                : String(localized: "已摘录")
        }()
        return Button {
            AppPreferences.shared.triggerSelectionHaptic()
            inspectedNotes = ReadingParagraphNotesBundle(notes: notes)
        } label: {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "note.text")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(verbatim: labelText)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(DS.AccentTheme.teal.readableText)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, 6)
            .frame(minHeight: DS.TouchTarget.minimum)
            .background(DS.AccentTheme.teal.softFill, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityIdentifier("reading.paragraphNotes.\(paragraphID)")
    }

    private func formatted(_ paragraph: BookReadingPage.Paragraph, chapterNotes: [ReadingAnnotation]) -> AttributedString {
        var text = AttributedString(paragraph.text)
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

private struct ReadingParagraphAction {
    let title: LocalizedStringResource
    let perform: @MainActor () -> Void
}

// On iPadOS 27.2 a SwiftUI paragraph menu can cancel a touch already on a row
// when presentation finishes. Give UIKit one menu for the whole interaction.
// Hosting the text itself keeps the original preview and leaves dragging to SwiftUI.
private struct PadReadingParagraph<Content: View>: UIViewRepresentable {
    let content: Content
    let actions: [ReadingParagraphAction]

    private var configuration: some UIContentConfiguration {
        UIHostingConfiguration { content }.margins(.all, 0).minSize(width: 0, height: 0)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = configuration.makeContentView()
        view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.actions = actions
        (view as? any UIContentView)?.configuration = configuration
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return uiView.systemLayoutSizeFitting(
            CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var actions: [ReadingParagraphAction] = []

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            // Keep the citation that was pressed even if the reader updates while the menu is open.
            UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [actions] _ in
                UIMenu(children: actions.map { item in
                    UIAction(title: String(localized: item.title)) { _ in item.perform() }
                })
            }
        }
    }
}
