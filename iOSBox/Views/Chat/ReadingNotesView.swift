import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FuguePersistence

@MainActor
private func optionalBinding<T: Sendable>(_ value: Binding<T?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}

struct ReadingNoteDraft: Identifiable {
    let id: UUID
    let citation: ReadingCitation
    let original: ReadingAnnotation.Snapshot?

    init(citation: ReadingCitation, original: ReadingAnnotation.Snapshot? = nil) {
        id = original?.id ?? UUID()
        self.citation = citation
        self.original = original
    }
}

struct ReadingPassageSelection: View {
    let source: ReadingCitation
    var throughChapter: Int?
    var onQuote: ((ReadingCitation) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var offlineText: String?
    @State private var selectedRange: NSRange?
    @State private var note: ReadingNoteDraft?
    @State private var focus: DeepReadingFocus?
    @State private var practiceMaterial: LearningMaterial?

    var body: some View {
        if let offlineText {
            NavigationStack { ModelWorkshop(mode: .local, input: offlineText) }
        } else if let note {
            ReadingNoteEditor(draft: note)
        } else if let focus {
            DeepReadingEditor(focus: focus, throughChapter: throughChapter)
        } else {
            let selectedCitation = source.selecting(selectedRange)
            NavigationStack {
                SelectableTextRepresentable(text: source.excerpt, selection: .constant(nil),
                    selectedRange: $selectedRange, identifier: "reading.selectText")
                    .navigationTitle("选择文本")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button("深度阅读") {
                                    if let selectedCitation { focus = DeepReadingFocus(selection: selectedCitation) }
                                }
                                Button("用这段练习") {
                                    if let selectedCitation {
                                        practiceMaterial = LearningMaterial(text: selectedCitation.excerpt,
                                                                            sourceTitle: selectedCitation.quoteHeading,
                                                                            origin: .book(selectedCitation))
                                    }
                                }
                            } label: {
                                Label("精读选文", systemImage: "book.pages")
                            }
                            .disabled(selectedCitation == nil)
                            .accessibilityIdentifier("reading.selectionMenu")
                        }
                        if let onQuote {
                            ToolbarItem(placement: .bottomBar) {
                                Button("引用并提问") {
                                    if let selectedCitation { onQuote(selectedCitation); dismiss() }
                                }
                                .disabled(selectedCitation == nil)
                                .accessibilityIdentifier("reading.quoteSelection")
                            }
                        }
                        ToolbarItem(placement: .bottomBar) {
                            Button("本机处理") { offlineText = selectedCitation?.excerpt }
                                .disabled(selectedCitation == nil)
                        }
                        ToolbarItem(placement: .bottomBar) {
                            Button("摘录与批注") {
                                if let selectedCitation { note = ReadingNoteDraft(citation: selectedCitation) }
                            }
                            .disabled(selectedCitation == nil)
                            .accessibilityIdentifier("reading.saveSelection")
                        }
                    }
            }
            .sheet(item: $practiceMaterial) { LearningMaterialSheet(material: $0) }
        }
    }
}

struct ReadingNoteEditor: View {
    let draft: ReadingNoteDraft
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var error: String?

    init(draft: ReadingNoteDraft) {
        self.draft = draft
        _text = State(initialValue: draft.original?.note ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: draft.citation.excerpt).textSelection(.enabled)
                        .accessibilityIdentifier("reading.noteExcerpt")
                } header: { Text(verbatim: "《\(draft.citation.documentTitle)》 · \(draft.citation.chapter)") }
                Section("批注") {
                    TextField("可选，写下你的想法", text: $text, axis: .vertical).lineLimit(4...12)
                        .accessibilityIdentifier("reading.noteText")
                }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle("摘录与批注")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.disabled(text.count > 16_000)
                }
            }
        }
    }

    private func save() {
        let citation = draft.citation
        guard let chapter = citation.chapterIndex, let offset = citation.utf16Offset else { return }
        let saved = ReadingAnnotation.Snapshot(id: draft.id, volumeID: citation.volumeID, bookTitle: citation.documentTitle,
            chapterTitle: citation.chapter, chapterIndex: chapter, utf16Offset: offset, excerpt: citation.excerpt,
            note: text.trimmingCharacters(in: .whitespacesAndNewlines), updatedAt: Date())
        do {
            guard saved.isValid, PersistenceController.canCommitUserData(in: context) else { throw BookImportError.cannotSave }
            let id = saved.id
            try context.transaction {
                if draft.original != nil {
                    guard let latest = try context.fetch(FetchDescriptor<ReadingAnnotation>(predicate: #Predicate { $0.id == id })).first,
                          latest.snapshot == draft.original else { throw BookImportError.cannotSave }
                    latest.apply(saved)
                } else {
                    context.insert(ReadingAnnotation(saved))
                }
                try context.save()
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct ReadingNotesView: View {
    var volumeID: UUID?
    var throughChapter: Int?
    let openOriginal: (ReadingCitation) -> Void
    @Query(sort: [SortDescriptor(\ReadingAnnotation.bookTitle), SortDescriptor(\ReadingAnnotation.chapterIndex),
                  SortDescriptor(\ReadingAnnotation.utf16Offset)]) private var notes: [ReadingAnnotation]
    @Query private var books: [BookVolume]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var edit: ReadingNoteDraft?
    @State private var removal: ReadingAnnotation.Snapshot?
    @State private var error: String?
    @State private var exportDocument: ReadingNotesDocument?
    @State private var copiedAllMarkdown = false
    @State private var searchQuery = ""
    @State private var onlyWithNotes = false

    private var visible: [ReadingAnnotation] {
        let volumes = throughChapter == nil ? [:] : Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.filter { item in
            guard volumeID == nil || item.volumeID == volumeID else { return false }
            if onlyWithNotes && item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            if !q.isEmpty {
                let matches = item.excerpt.localizedStandardContains(q) || item.note.localizedStandardContains(q)
                    || item.bookTitle.localizedStandardContains(q) || item.chapterTitle.localizedStandardContains(q)
                guard matches else { return false }
            }
            guard let throughChapter else { return true }
            guard let titles = volumes[item.volumeID]?.chapterTitles,
                  titles.indices.contains(item.chapterIndex), item.chapterIndex <= throughChapter else { return false }
            // A legacy progressive PDF can have a different page at the stored ordinal.
            return titles[item.chapterIndex] == item.chapterTitle
        }
    }

    var body: some View {
        let entries = visible
        let bookIDs = Set(books.map(\.id))
        let hasActiveFilter = !searchQuery.isEmpty || onlyWithNotes
        let sections = Dictionary(grouping: entries, by: \.volumeID).values.sorted {
            ($0[0].bookTitle, $0[0].volumeID.uuidString) < ($1[0].bookTitle, $1[0].volumeID.uuidString)
        }
        List {
            if !notes.isEmpty {
                Section { Toggle("仅显示含批注的摘录", isOn: $onlyWithNotes) }
            }
            if entries.isEmpty {
                ContentUnavailableView(
                    hasActiveFilter ? String(localized: "没有匹配的摘录") : String(localized: "暂无摘录"),
                    systemImage: "book.pages",
                    description: Text(hasActiveFilter
                                      ? String(localized: "尝试更换搜索词或关闭仅看批注筛选。")
                                      : String(localized: "在书中长按段落，选择「摘录与批注」。"))
                )
            }
            ForEach(sections, id: \.first?.volumeID) { group in
                Section {
                    ForEach(group) { entry in
                        let snapshot = entry.snapshot
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: entry.chapterTitle).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: entry.excerpt).textSelection(.enabled)
                            if !entry.note.isEmpty { Text(verbatim: entry.note).font(.callout).foregroundStyle(.secondary) }
                            HStack {
                                if bookIDs.contains(entry.volumeID) {
                                    Button("回到原文") { openOriginal(snapshot.citation) }
                                } else { Text("原书已移除").font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                Button("编辑批注") { edit = .init(citation: snapshot.citation, original: snapshot) }
                            }
                            .buttonStyle(.borderless)
                        }
                        .swipeActions { Button("删除", role: .destructive) { removal = snapshot } }
                    }
                } header: { Text(verbatim: group[0].bookTitle) }
            }
        }
        .searchable(text: $searchQuery, prompt: "搜索摘录、批注或书名")
        .navigationTitle("阅读笔记")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    UIPasteboard.general.string = ReadingAnnotation.markdown(entries.map(\.snapshot))
                    AppPreferences.shared.triggerLightHaptic()
                    copiedAllMarkdown = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedAllMarkdown = false
                    }
                } label: {
                    Label(
                        copiedAllMarkdown ? String(localized: "已复制") : String(localized: "复制 Markdown"),
                        systemImage: copiedAllMarkdown ? "checkmark" : "doc.on.doc"
                    )
                }
                .disabled(entries.isEmpty)
                .accessibilityIdentifier("readingNotes.copyMarkdown")

                Button {
                    exportDocument = ReadingNotesDocument(markdown: ReadingAnnotation.markdown(entries.map(\.snapshot)))
                } label: { Label("导出 Markdown", systemImage: "square.and.arrow.up") }
                .disabled(entries.isEmpty)
            }
        }
        .sheet(item: $edit) { ReadingNoteEditor(draft: $0) }
        .fileExporter(isPresented: optionalBinding($exportDocument), document: exportDocument,
                      contentType: ReadingNotesDocument.markdownType, defaultFilename: String(localized: "阅读笔记") + ".md") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .confirmationDialog("删除这条摘录及批注？", isPresented: optionalBinding($removal), presenting: removal) { item in
            Button("删除", role: .destructive) {
                do {
                    let id = item.id
                    if let note = try context.fetch(FetchDescriptor<ReadingAnnotation>(predicate: #Predicate { $0.id == id })).first {
                        try PendingSyncDeletions.delete(note, kind: .readingAnnotation, id: id, in: context)
                        try? PendingSyncDeletions.flush(in: context.container, to: .shared)
                    }
                } catch { self.error = error.localizedDescription }
            }
        }
        .alert("无法更新阅读笔记", isPresented: optionalBinding($error)) { Button("好") { } } message: { Text(error ?? "") }
    }
}

struct ReadingNotesDocument: FileDocument {
    static let markdownType = UTType(filenameExtension: "md") ?? .plainText
    static var readableContentTypes: [UTType] { [markdownType] }
    let markdown: String
    init(markdown: String) { self.markdown = markdown }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        markdown = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(markdown.utf8))
    }
}

struct ShelfReadingNotesSheet: View {
    let quote: (ReadingCitation) -> Void
    @State private var source: ReadingCitation?
    @State private var request: ReadingRequest?
    @State private var place = BookReadingPlace()

    var body: some View {
        NavigationStack {
            ReadingNotesView { citation in
                request = ReadingRequest(chapter: citation.chapterIndex, citation: citation)
                source = citation
            }
            .navigationDestination(isPresented: optionalBinding($source)) {
                if let source {
                    BookOriginalView(volumeID: source.volumeID, throughChapter: nil, request: $request, place: $place,
                                     openShelf: nil, quote: quote)
                }
            }
        }
    }
}
