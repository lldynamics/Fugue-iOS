import SwiftData
import SwiftUI
import FugueCore

struct DocumentComparisonView: View {
    let first: BookVolume
    let second: BookVolume
    let onCreate: (Conversation) -> Void
    @Environment(\.modelContext) private var context
    @State private var firstChapter: Int?
    @State private var secondChapter: Int?
    @State private var reversed = false
    @State private var completed: DocumentComparison.Pair?
    @State private var result: DocumentComparison.Result?
    @State private var error: String?
    @State private var draftError: String?
    @State private var selection = Set<Int>()
    @State private var filter = 0
    @State private var report: WorkDocument?
    @State private var reviewing = false
    @State private var includeImpact = false

    private var pair: DocumentComparison.Pair? {
        guard !first.isDeleted, !second.isDeleted, first.id != second.id else { return nil }
        let a = DocumentComparison.Document(id: first.id, title: first.title, chapters: first.chapterManifest, selected: firstChapter)
        let b = DocumentComparison.Document(id: second.id, title: second.title, chapters: second.chapterManifest, selected: secondChapter)
        return reversed ? .init(before: b, after: a) : .init(before: a, after: b)
    }

    var body: some View {
        let input = pair
        List {
            if let input {
                Section {
                    scope(input.before, isOld: true, selected: reversed ? $secondChapter : $firstChapter)
                    scope(input.after, isOld: false, selected: reversed ? $firstChapter : $secondChapter)
                    Button { reversed.toggle() } label: {
                        Label("交换新旧版本", systemImage: "arrow.up.arrow.down")
                    }
                    .accessibilityIdentifier("comparison.swap")
                } footer: {
                    Text("在本机逐行对照已导入的正文，忽略空行、章节标题和排版。相邻替换按顺序配对，移动的内容可能显示为删除和新增。")
                }

                if completed == input, let result {
                    Section {
                        if result.changes.isEmpty {
                            Label("所选范围内正文一致", systemImage: "equal.circle")
                        } else {
                            Text("修改 \(result.modified) · 新增 \(result.added) · 删除 \(result.removed)")
                                .font(.headline)
                                .accessibilityIdentifier("comparison.summary")
                        }
                    }
                    if !result.changes.isEmpty {
                        DisclosureGroup("筛选与批量处理", isExpanded: $reviewing) {
                            Picker("筛选", selection: $filter) {
                                Text("全部").tag(0)
                                Text("修改").tag(1)
                                Text("新增").tag(2)
                                Text("删除").tag(3)
                                Text("数字或单位变化").tag(4)
                            }
                            Button("选择当前结果") { selection = Set(filtered(result).map(\.id)) }
                            Button("取消选择") { selection = [] }
                            Toggle("报告中包含相关笔记与对话摘录", isOn: $includeImpact)
                            Button("整理变更报告") { makeReport(input, result) }.disabled(selection.isEmpty)
                            Button("组合提问（\(selection.count)）") {
                                let sources = result.changes.filter { selection.contains($0.id) }.flatMap(\.sources)
                                do {
                                    guard input == pair else { throw ChatMaterial.Failure.changed }
                                    let prompt = String(localized: "按顺序分析变更，核对数字和单位，列出待复核事项。")
                                    onCreate(try ReadingDraftRequest(text: prompt, sources: sources).create(in: context))
                                } catch { draftError = error.localizedDescription }
                            }.disabled(selection.isEmpty)
                            Button("关联为前后版本") {
                                do { try VersionLink.connect(input.before.id, input.after.id, in: context) }
                                catch { draftError = error.localizedDescription }
                            }
                        }
                    }
                    ForEach(filtered(result)) { change in
                        Section {
                            if reviewing {
                                Toggle("选择", isOn: Binding(get: { selection.contains(change.id) }, set: { value in
                                    if value { selection.insert(change.id) } else { selection.remove(change.id) }
                                }))
                                if change.numericChange {
                                    Text(verbatim: change.numberSummary).font(.callout.monospacedDigit()).foregroundStyle(DS.StatusText.warning)
                                }
                            }
                            if let before = change.before { passage(before, isOld: true) }
                            if let after = change.after { passage(after, isOld: false) }
                            if change.kind == .changed {
                                Button { discuss(change, from: input) } label: {
                                    Label("用两段原文起草问题", systemImage: "quote.bubble")
                                }
                                .accessibilityIdentifier("comparison.draft.\(change.id)")
                            }
                        } header: {
                            switch change.kind {
                            case .added: Label("新增", systemImage: "plus.circle")
                            case .removed: Label("删除", systemImage: "minus.circle")
                            case .changed: Label("修改", systemImage: "pencil")
                            }
                        } footer: {
                            if change.shortened {
                                Text("长行仅展示和引用其中 480 字，点按可查看原文。")
                            }
                        }
                    }
                } else if completed == input, let error {
                    Text(verbatim: error).foregroundStyle(DS.StatusText.error)
                } else {
                    ProgressView("正在对照正文…")
                }
            } else {
                ContentUnavailableView("未找到这本书", systemImage: "books.vertical")
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle("对照两个版本")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: input) {
            guard let input else { return }
            do {
                let matches = try await input.compare()
                try Task.checkCancellation()
                result = matches
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                result = nil
                self.error = error.localizedDescription
            }
            includeImpact = false
            selection = []
            filter = 0
            completed = input
        }
        .sheet(item: $report) { WorkDocumentEditor(seed: $0) }
        .alert("无法保存草稿", isPresented: Binding(get: { draftError != nil }, set: { if !$0 { draftError = nil } })) {
            Button("好") { draftError = nil }
        } message: { Text(verbatim: draftError ?? "") }
    }

    private func filtered(_ result: DocumentComparison.Result) -> [DocumentComparison.Change] {
        switch filter {
        case 1: result.changes.filter { $0.kind == .changed }
        case 2: result.changes.filter { $0.kind == .added }
        case 3: result.changes.filter { $0.kind == .removed }
        case 4: result.changes.filter(\.numericChange)
        default: result.changes
        }
    }

    private func makeReport(_ input: DocumentComparison.Pair, _ result: DocumentComparison.Result) {
        guard input == pair else { return }
        let changes = result.changes.filter { selection.contains($0.id) }
        let title = input.before.title + " → " + input.after.title
        let rows = changes.map { change in
            let lines = change.sources.map { $0.quoteHeading + "\n" + $0.excerpt }
            let caption = change.kind == .changed ? String(localized: "修改") :
                (change.kind == .added ? String(localized: "新增") : String(localized: "删除"))
            return (["## " + caption] + lines + [change.shortened ? "…" : "", change.numericChange ? change.numberSummary : ""]).joined(separator: "\n")
        }
        do {
            let impacted = includeImpact ? try VersionLink.impact(of: changes.compactMap(\.before), in: context) : []
            report = WorkDocument(title: title, body: (["# " + title] + rows + impacted).joined(separator: "\n\n"))
        } catch { draftError = error.localizedDescription }
    }

    private func scope(_ document: DocumentComparison.Document, isOld: Bool, selected: Binding<Int?>) -> some View {
        let label = isOld ? String(localized: "旧版") : String(localized: "新版")
        return NavigationLink {
            ComparisonChapterPicker(document: document, selected: selected)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label + " · " + document.title).font(.headline)
                if first.title == second.title {
                    let date = first.id == document.id ? first.importedAt : second.importedAt
                    Text(verbatim: date.formatted(date: .abbreviated, time: .standard))
                        .font(.caption).foregroundStyle(DS.Surface.inkSecondary)
                }
                if let index = selected.wrappedValue, document.chapters.indices.contains(index) {
                    Text(verbatim: "\(index + 1). " + document.chapters[index].title).font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("全部章节").font(.footnote).foregroundStyle(DS.Surface.inkSecondary)
                }
            }
        }
    }

    private func passage(_ source: ReadingCitation, isOld: Bool) -> some View {
        NavigationLink {
            SourceReader(source: source)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                let label = isOld ? String(localized: "旧版") : String(localized: "新版")
                Text(verbatim: "\(label) · \(source.chapter) · #\(source.number)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isOld ? DS.AccentTheme.vermilion.readableText : DS.AccentTheme.teal.readableText)
                Text(verbatim: source.excerpt).font(.callout)
            }
        }
        .accessibilityHint("查看原文")
        .accessibilityIdentifier(isOld ? "comparison.old.\(source.number)" : "comparison.new.\(source.number)")
    }

    private func discuss(_ change: DocumentComparison.Change, from input: DocumentComparison.Pair) {
        guard pair == input, !AppLockController.shared.effectiveIsLocked() else {
            draftError = ChatMaterial.Failure.changed.localizedDescription
            return
        }
        let prompt = String(localized: "第一段是旧版，第二段是新版。请列出两段文字的变化，引用原句，并说明哪些影响还需更多上下文才能判断。")
        do {
            let chat = try ReadingDraftRequest(text: prompt, sources: change.sources).create(in: context)
            onCreate(chat)
        } catch { draftError = error.localizedDescription }
    }
}

private struct ComparisonChapterPicker: View {
    let document: DocumentComparison.Document
    @Binding var selected: Int?
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let matching = document.chapters.indices.filter { index in
            query.isEmpty || document.chapters[index].title.localizedStandardContains(query) || String(index + 1).contains(query)
        }
        List {
            choice(String(localized: "全部章节"), value: nil)
            ForEach(matching, id: \.self) { index in
                choice("\(index + 1). " + document.chapters[index].title, value: index)
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .navigationTitle(document.title)
        .searchable(text: $query, prompt: "搜索章节")
    }

    private func choice(_ title: String, value: Int?) -> some View {
        Button {
            selected = value
            dismiss()
        } label: {
            HStack {
                Text(verbatim: title)
                Spacer()
                if selected == value { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selected == value ? .isSelected : [])
    }
}
