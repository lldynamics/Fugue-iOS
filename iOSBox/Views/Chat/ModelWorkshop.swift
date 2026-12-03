#if canImport(FoundationModels)
import FoundationModels
#endif
import SwiftData
import SwiftUI

enum LabMode: String, Identifiable, CaseIterable {
    case blind = "盲测题库", extract = "资料提取表", review = "接力审稿", local = "本机摘要与改写"
    var id: Self { self }
    var title: String {
        switch self {
        case .blind: String(localized: "盲测题库")
        case .review: String(localized: "接力审稿")
        case .extract: String(localized: "资料提取表")
        case .local: String(localized: "本机摘要与改写")
        }
    }
}

struct BlindCase: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var prompt: String
    var rubric: String
    var attachments: [MessageAttachment]
    var rounds: [Round] = []
    struct Answer: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        let model: String
        let text: String
        let cost: String
        let seconds: Double
        var failed: Bool? = nil
    }
    struct Round: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        let date: Date
        let answers: [Answer]
        var vote: String?
    }
}

@MainActor enum BlindLibrary {
    static let maximumCases = 200
    static let maximumRoundsPerCase = 64

    static func url() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ModelEvaluationCases.json")
    }
    static func read(from fileURL: URL? = nil) throws -> [BlindCase] {
        let file = try fileURL ?? url()
        do {
            return try JSONDecoder().decode([BlindCase].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
    static func change(at fileURL: URL? = nil, _ edit: (inout [BlindCase]) throws -> Void) throws -> [BlindCase] {
        let file = try fileURL ?? url()
        var cases = try read(from: file)
        try edit(&cases)
        try JSONEncoder().encode(cases).write(to: file, options: [.atomic, .completeFileProtection])
        return cases
    }

    static func merge(_ local: [BlindCase], with incoming: [BlindCase]) -> [BlindCase] {
        guard !incoming.isEmpty else { return local }
        var result = local
        var indexByID = Dictionary(uniqueKeysWithValues: result.enumerated().map { ($0.element.id, $0.offset) })
        for incomingCase in incoming {
            if let existingIndex = indexByID[incomingCase.id] {
                var merged = result[existingIndex]
                var roundIndexByID = Dictionary(uniqueKeysWithValues: merged.rounds.enumerated().map { ($0.element.id, $0.offset) })
                for round in incomingCase.rounds {
                    if let rIdx = roundIndexByID[round.id] {
                        if merged.rounds[rIdx].vote == nil, let vote = round.vote {
                            merged.rounds[rIdx].vote = vote
                        }
                    } else if merged.rounds.count < maximumRoundsPerCase {
                        roundIndexByID[round.id] = merged.rounds.count
                        merged.rounds.append(round)
                    }
                }
                merged.rounds.sort { $0.date < $1.date }
                result[existingIndex] = merged
            } else if result.count < maximumCases {
                var bounded = incomingCase
                if bounded.rounds.count > maximumRoundsPerCase {
                    bounded.rounds = Array(bounded.rounds.suffix(maximumRoundsPerCase))
                }
                indexByID[bounded.id] = result.count
                result.append(bounded)
            }
        }
        return result
    }

    @discardableResult
    static func mergeImported(_ incoming: [BlindCase], at fileURL: URL? = nil) throws -> [BlindCase] {
        guard !incoming.isEmpty else { return try read(from: fileURL) }
        return try change(at: fileURL) { saved in
            saved = merge(saved, with: incoming)
        }
    }
}

struct ModelWorkshop: View {
    let mode: LabMode
    var initialAttachments: [MessageAttachment] = []
    @State var input: String = ""
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \BookVolume.title) private var books: [BookVolume]
    @State private var primary = ""
    @State private var secondary = ""
    @FocusState private var inputFocused: Bool
    @State private var rubric = ""
    @State private var cases: [BlindCase] = []
    @State private var caseID: UUID?
    @State private var blindModels = Set<String>()
    @State private var selectedBooks = Set<UUID>()
    private enum LocalAction: String, CaseIterable, Identifiable {
        case summarize = "摘要"
        case rewrite = "改写"
        case extractTags = "提取标签"

        var id: Self { self }

        var title: String {
            switch self {
            case .summarize: String(localized: "摘要")
            case .rewrite: String(localized: "改写")
            case .extractTags: String(localized: "提取标签")
            }
        }
    }

    @State private var fields = String(localized: "项目,数量,单价,币种")
    @State private var rows: [ExtractCell] = []
    @State private var previewedSources: [KnowledgePassage] = []
    @State private var extractionProgress: (completed: Int, total: Int)? = nil
    @State private var showsExtractionPreview = false
    @State private var pendingExtractionModel: TaskModel?
    @State private var casePendingDeletion: BlindCase?
    @State private var draft = ""
    @State private var patch: DraftRevision?
    @State private var accepted = Set<Int>()
    @State private var critique = ""
    @State private var revision = ""
    @State private var showsRevisionConflict = false
    @State private var localAction: LocalAction = .summarize
    @State private var issue = ""
    @State private var task: Task<Void, Never>?
    @State private var consent = AIConsentGate()
    @State private var exportURL: URL?
    @State private var preferences = AppPreferences.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var options: [TaskModel] { TaskModel.options(providers) }
    private var current: BlindCase? { cases.first { $0.id == caseID } }
    private var columns: [String] {
        fields.components(separatedBy: CharacterSet(charactersIn: ",，")).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    struct ExtractCell: Identifiable, Equatable {
        var id = UUID()
        var value: String
        let column: String
        let row: Int
        let source: ReadingCitation?
    }
    var body: some View {
        Form {
            Group {
                if mode == .blind { blindControls }
                if mode == .extract { extractionControls }
                if mode == .blind || mode == .review || mode == .local {
                    Section(mode == .local ? "原文" : "任务") {
                        TextField("输入或粘贴文本", text: $input, axis: .vertical).lineLimit(3...10)
                            .focused($inputFocused).accessibilityIdentifier("modelWorkshop.input")
                    }
                }
                if mode == .local {
                    Picker("操作", selection: $localAction) {
                        ForEach(LocalAction.allCases) { action in
                            Text(action.title).tag(action)
                        }
                    }
                }
                if mode == .review || mode == .extract {
                    TaskModelPicker(providers: providers, choice: $primary, title: mode == .review ? "起草与修订" : "提取模型")
                    if mode == .review { TaskModelPicker(providers: providers, choice: $secondary, title: "审校") }
                }
            }.disabled(task != nil)
            if mode == .review || mode == .blind || mode == .extract { pricingPreview }
            if task == nil { Button(action: begin) { Text(runLabel) }.accessibilityIdentifier("modelWorkshop.run") }
            else {
                Button("停止任务") { task?.cancel() }
                if let progress = extractionProgress, progress.total > 1 {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        Text("正在分批提取：第 \(progress.completed) / \(progress.total) 批…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.secondary) }
            if mode == .blind { blindResults }
            if mode == .extract { extractionResults }
            if horizontalSizeClass == .regular && !draft.isEmpty && !critique.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: DS.Spacing.md) {
                        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                            Label("原稿", systemImage: "doc.text")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                            Divider().overlay(DS.Surface.hairline)
                            Text(draft)
                                .font(.subheadline)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.subtle, padding: DS.Spacing.md)

                        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                            Label("审校意见", systemImage: "checklist")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(theme.readableText)
                            Divider().overlay(DS.Surface.hairline)
                            Text(critique)
                                .font(.subheadline)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.subtle, padding: DS.Spacing.md)
                    }
                    .padding(.vertical, DS.Spacing.xxs)
                }
            } else {
                if !draft.isEmpty { Section("原稿") { Text(draft).textSelection(.enabled) } }
                if !critique.isEmpty { Section("审校意见") { Text(critique).textSelection(.enabled) } }
            }
            if !revision.isEmpty || (mode == .review && patch != nil) {
                if mode == .review, let patch {
                    Section("逐项采纳修订") {
                        ForEach(patch.changes.filter(\.changed)) { edit in
                            Toggle(isOn: Binding(get: { accepted.contains(edit.id) }, set: { on in
                                guard let result = patch.applying(edit, accept: on, accepted: accepted, to: revision) else {
                                    showsRevisionConflict = true
                                    return
                                }
                                if on { accepted.insert(edit.id) } else { accepted.remove(edit.id) }
                                revision = result
                            })) {
                                VStack(alignment: .leading) {
                                    ForEach(edit.before.indices, id: \.self) { Text("− " + edit.before[$0]).foregroundStyle(.red) }
                                    ForEach(edit.after.indices, id: \.self) { Text("+ " + edit.after[$0]).foregroundStyle(.green) }
                                }
                            }
                            .accessibilityIdentifier("modelWorkshop.revisionToggle.\(edit.id)")
                        }
                    }
                }
                Section("结果（可编辑）") {
                    TextEditor(text: $revision)
                        .frame(minHeight: 120)
                        .accessibilityIdentifier("modelWorkshop.revisionResult")
                    ShareLink(item: revision)
                }
            }
        }.accessibilityIdentifier("modelWorkshop.form")
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if inputFocused {
                    Button("完成") { inputFocused = false }.accessibilityIdentifier("modelWorkshop.dismissKeyboard")
                }
            }
        }
        .navigationTitle(mode.title).aiConsentSheet(consent)
        .alert("请手动合并这处修订", isPresented: $showsRevisionConflict) {
            Button("好", role: .cancel) {}
        } message: {
            Text("当前编辑结果已保留。请对照这处修订，在结果中调整对应文字。")
        }
        .confirmationDialog(
            "确认删除这道盲测题？",
            isPresented: Binding(get: { casePendingDeletion != nil }, set: { if !$0 { casePendingDeletion = nil } }),
            titleVisibility: .visible,
            presenting: casePendingDeletion
        ) { target in
            Button("删除题目与历史轮次", role: .destructive) {
                casePendingDeletion = nil
                do {
                    cases = try BlindLibrary.change { $0.removeAll { $0.id == target.id } }
                    if caseID == target.id { caseID = nil }
                } catch { issue = error.localizedDescription }
            }
            Button("取消", role: .cancel) { casePendingDeletion = nil }
        } message: { target in
            Text("「\(String(target.prompt.prefix(40)))」及其所有已记录的盲测结果将被删除。")
        }
        .sheet(isPresented: $showsExtractionPreview, onDismiss: { pendingExtractionModel = nil }) {
            let batchCount = DocumentBatchExtractor.partitionBatches(from: previewedSources).count
            NavigationStack {
                List {
                    if batchCount > 1 {
                        Section {
                            Label("正文较大，将自动分为 \(batchCount) 批依次提取并合并去重（保留原章节出处）。", systemImage: "rectangle.stack")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(previewedSources) { source in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: source.sectionTitle).font(.headline)
                            Text(verbatim: String(source.excerpt.prefix(4_000)))
                                .textSelection(.enabled)
                            if source.excerpt.count > 4_000 {
                                Text("预览已折叠后续 \(source.excerpt.count - 4_000) 字，提取时会发送完整正文。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .navigationTitle("发送正文预览")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(pendingExtractionModel != nil ? String(localized: "取消") : String(localized: "完成")) {
                            pendingExtractionModel = nil
                            showsExtractionPreview = false
                        }
                    }
                    if let pending = pendingExtractionModel {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("确认并提取") {
                                pendingExtractionModel = nil
                                showsExtractionPreview = false
                                runConfirmedExtraction(with: pending)
                            }
                            .fontWeight(.semibold)
                        }
                    }
                }
            }
        }
        .onChange(of: rows) { exportURL = nil }
        .onAppear {
            if mode == .blind { do { cases = try BlindLibrary.read() } catch { issue = error.localizedDescription } }
            if mode == .review {
                if primary.isEmpty, let first = options.first {
                    primary = first.id
                }
                if secondary.isEmpty {
                    secondary = options.first(where: { $0.id != primary })?.id ?? primary
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            if mode == .review, patch == nil, ProcessInfo.processInfo.arguments.contains("-ui-test-review-revision") {
                draft = "Original opening\nBody"
                revision = "Revised opening\nBody"
                let edits = DraftRevision(original: draft, revision: revision)
                patch = edits
                accepted = Set(edits.changes.filter(\.changed).map(\.id))
            }
            #endif
        }
        .onDisappear { task?.cancel() }.onChange(of: phase) { if phase == .background { task?.cancel() } }
    }
    @ViewBuilder private var pricingPreview: some View {
        let models: [TaskModel] = switch mode {
        case .blind: options.filter { blindModels.contains($0.id) }
        case .review: [primary, secondary, primary].compactMap { key in options.first { $0.id == key } }
        case .extract, .local: [primary].compactMap { key in options.first { $0.id == key } }
        }
        if !models.isEmpty {
            let extractionBytes: Int = {
                guard mode == .extract else { return 0 }
                var bytes = 0
                for book in books where selectedBooks.contains(book.id) {
                    for chapter in book.chapterManifest {
                        bytes += min(DocumentBatchExtractor.maximumTotalBytes - bytes, max(0, chapter.byteSize))
                    }
                }
                return bytes
            }()
            let extractionBatches = mode == .extract ? max(1, DocumentBatchExtractor.estimatedBatchCount(forTotalBytes: extractionBytes)) : 1
            let estimatedBaseTokens: Int = {
                if mode == .extract {
                    return TokenEstimator.estimateTokens(for: fields) * extractionBatches + (extractionBytes + 2) / 3
                }
                return TokenEstimator.estimateTokens(for: input, attachments: mode == .blind ? current?.attachments ?? initialAttachments : [])
            }()
            let totals = models.enumerated().reduce(into: [String: Double]()) { sums, pair in
                let (step, model) = pair
                guard let rates = ModelPricingDisplay.configuredRates(for: model.spec) else { return }
                let context = estimatedBaseTokens + (mode == .review ? step * 2048 : 0)
                let estOut = mode == .extract ? Double(4096 * extractionBatches) : 2048.0
                sums[rates.currency, default: 0] += (Double(context) * rates.input + estOut * rates.output) / 1_000_000
            }
            Section("运行前费用预估") {
                ForEach(totals.keys.sorted(), id: \.self) { currency in
                    Text(RequestLedger.costText(totals[currency, default: 0], currency: currency))
                }
                if mode == .extract && extractionBatches > 1 {
                    Text("所选资料较大，将自动分 \(extractionBatches) 批依次提取并去重合并。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if models.contains(where: { ModelPricingDisplay.configuredRates(for: $0.spec) == nil }) {
                    Text("部分模型单价未知")
                }
                Text(mode == .extract
                     ? "按每批最多 4,096 个输出 Token 估算；服务商实际用量及重试会影响最终费用。"
                     : "按每步最多 2,048 个输出 Token 估算；服务商实际用量及重试会影响最终费用。")
                    .font(.caption)
            }
        }
    }
    private var runLabel: String {
        switch mode {
        case .blind: String(localized: "保存并盲测（\(blindModels.count) 次请求）")
        case .extract: String(localized: "发送所选资料并提取")
        case .review: String(localized: "起草、审校并修订（3 次请求）")
        case .local: String(localized: "在本机运行")
        }
    }
    @ViewBuilder private var blindControls: some View {
        Section("题库") {
            Picker("题目", selection: $caseID) {
                Text("新题目").tag(nil as UUID?)
                ForEach(cases) { Text(String($0.prompt.prefix(45))).tag(Optional($0.id)) }
            }.onChange(of: caseID) { if let current { input = current.prompt; rubric = current.rubric } }
            if let current { Button("删除这道题", role: .destructive) {
                casePendingDeletion = current
            } }
            TextField("评分标准", text: $rubric)
            Button("仅保存题目") {
                guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                do {
                    let item = BlindCase(prompt: input, rubric: rubric, attachments: current?.attachments ?? initialAttachments)
                    cases = try BlindLibrary.change { $0.append(item) }
                    caseID = item.id
                } catch { issue = error.localizedDescription }
            }.disabled(input.isEmpty || (current?.prompt == input && current?.rubric == rubric))
            let attachments = current?.attachments ?? initialAttachments
            ForEach(attachments) { Text($0.fileName).font(.caption) }
        }
        Section("选择 2–4 个模型") {
            ForEach(options) { model in
                Toggle(model.recipient, isOn: Binding(get: { blindModels.contains(model.id) }, set: { on in
                    if on { if blindModels.count < 4 { blindModels.insert(model.id) } } else { blindModels.remove(model.id) }
                }))
            }
        }
    }
    @ViewBuilder private var blindResults: some View {
        if let current {
            ForEach(current.rounds.reversed()) { round in
                Section(round.date.formatted()) {
                    if horizontalSizeClass == .regular {
                        VStack(alignment: .leading, spacing: DS.Spacing.md) {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 260), spacing: DS.Spacing.md, alignment: .top)],
                                spacing: DS.Spacing.md
                            ) {
                                ForEach(Array(round.answers.enumerated()), id: \.element.id) { index, answer in
                                    let isSelected = round.vote == "回答 \(index + 1)"
                                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                                        HStack(spacing: DS.Spacing.xs) {
                                            Text("回答 \(index + 1)")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(.primary)
                                            if isSelected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(theme.readableText)
                                            }
                                            Spacer(minLength: 0)
                                        }

                                        if round.vote != nil {
                                            Text("\(answer.model) · \(answer.seconds.formatted()) s · \(answer.cost)")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(DS.Surface.inkSecondary)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                                        }

                                        Text(answer.text)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)

                                        if round.vote == nil && answer.failed != true {
                                            Spacer(minLength: 0)
                                            Button {
                                                vote("回答 \(index + 1)", round: round.id)
                                            } label: {
                                                Text("采纳回答 \(index + 1)")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .padding(.horizontal, DS.Spacing.md)
                                                    .padding(.vertical, 8)
                                                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                                                    .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .hoverEffect(.highlight)
                                            .accessibilityIdentifier("modelWorkshop.vote.\(index)")
                                        }
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .dsCard(
                                        cornerRadius: DS.Radius.md,
                                        fill: DS.Surface.subtle,
                                        borderColor: isSelected ? theme.tintColor.opacity(0.45) : DS.Surface.hairline,
                                        padding: DS.Spacing.md
                                    )
                                }
                            }

                            Divider().overlay(DS.Surface.hairline)

                            if let selectedVote = round.vote {
                                HStack(spacing: DS.Spacing.xs) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(theme.readableText)
                                    Text("选择 · \(localizedVote(selectedVote))")
                                        .font(.subheadline.weight(.semibold))
                                        .accessibilityIdentifier("modelWorkshop.selection")
                                }
                            } else {
                                HStack(spacing: DS.Spacing.sm) {
                                    Button {
                                        vote("平局", round: round.id)
                                    } label: {
                                        Text("平局")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, DS.Spacing.md)
                                            .frame(minHeight: DS.TouchTarget.minimum)
                                            .background(DS.Surface.subtle, in: Capsule())
                                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)

                                    Button {
                                        vote("都不满意", round: round.id)
                                    } label: {
                                        Text("都不满意")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, DS.Spacing.md)
                                            .frame(minHeight: DS.TouchTarget.minimum)
                                            .background(DS.Surface.subtle, in: Capsule())
                                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)

                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(.vertical, DS.Spacing.xxs)
                    } else {
                        ForEach(Array(round.answers.enumerated()), id: \.element.id) { index, answer in
                            Text("回答 \(index + 1)").bold()
                            Text(answer.text).textSelection(.enabled)
                            if round.vote != nil {
                                Text("\(answer.model) · \(answer.seconds.formatted()) s · \(answer.cost)").font(.caption)
                            } else if answer.failed != true { Button("采纳回答 \(index + 1)") { vote("回答 \(index + 1)", round: round.id) }.accessibilityIdentifier("modelWorkshop.vote.\(index)") }
                        }
                        if let vote = round.vote { Text("选择 · \(localizedVote(vote))").accessibilityIdentifier("modelWorkshop.selection") }
                        else { Button("平局") { vote("平局", round: round.id) }; Button("都不满意") { vote("都不满意", round: round.id) } }
                    }
                }
            }
        }
    }
    private func localizedVote(_ vote: String) -> String {
        switch vote {
        case "平局": return String(localized: "平局")
        case "都不满意": return String(localized: "都不满意")
        case "有效回答不足": return String(localized: "有效回答不足")
        default:
            if vote.hasPrefix("回答 "), let number = Int(vote.dropFirst("回答 ".count)) {
                return String(localized: "回答 \(number)")
            }
            return vote
        }
    }
    private func vote(_ value: String, round: UUID) {
        do {
            cases = try BlindLibrary.change { saved in
                guard let i = saved.firstIndex(where: { $0.id == caseID }),
                      let j = saved[i].rounds.firstIndex(where: { $0.id == round }) else { return }
                saved[i].rounds[j].vote = value
            }
        } catch { issue = error.localizedDescription }
    }
    @ViewBuilder private var extractionControls: some View {
        Section("发送完整正文的资料") {
            ForEach(books) { book in
                Toggle(book.title, isOn: Binding(get: { selectedBooks.contains(book.id) }, set: { on in
                    if on { selectedBooks.insert(book.id) } else { selectedBooks.remove(book.id) }
                }))
            }
        }
        Button("预览将发送的正文") {
            task = Task {
                defer { task = nil }
                do {
                    previewedSources = try await extractionSources()
                    try Task.checkCancellation()
                    showsExtractionPreview = true
                } catch { if !Task.isCancelled { issue = error.localizedDescription } }
            }
        }.disabled(selectedBooks.isEmpty)
        TextField("字段（逗号分隔）", text: $fields)
    }
    private func cellValueBinding(id: UUID) -> Binding<String> {
        Binding(
            get: { rows.first(where: { $0.id == id })?.value ?? "" },
            set: { newValue in
                if let idx = rows.firstIndex(where: { $0.id == id }) {
                    rows[idx].value = newValue
                }
            }
        )
    }

    private func rowCitations(in rowCells: [ExtractCell]) -> [ReadingCitation] {
        var unique: [ReadingCitation] = []
        for cell in rowCells {
            if let source = cell.source, !unique.contains(source) {
                unique.append(source)
            }
        }
        return unique
    }

    private var exportCSVButton: some View {
        Button("生成 CSV") {
            do {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(String(localized: "提取"))-\(UUID()).csv")
                try Data(Self.csv(rows).utf8).write(to: url, options: [.atomic, .completeFileProtection])
                exportURL = url
            } catch { issue = error.localizedDescription }
        }
    }

    @ViewBuilder private var extractionResults: some View {
        if !rows.isEmpty {
            let tableColumns: [String] = {
                let firstRowCols = rows.filter { $0.row == 1 }.map(\.column)
                return firstRowCols.isEmpty ? columns : firstRowCols
            }()
            if horizontalSizeClass == .regular && !columns.isEmpty && !tableColumns.isEmpty {
                let rowNumbers = Array(Set(rows.map(\.row))).sorted()
                Section {
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                Text(verbatim: "#")
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                    .frame(width: 44, alignment: .center)
                                    .padding(.vertical, 10)

                                ForEach(tableColumns, id: \.self) { col in
                                    Rectangle().fill(DS.Surface.hairline).frame(width: 1)
                                    Text(verbatim: col)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .padding(.horizontal, DS.Spacing.sm)
                                        .padding(.vertical, 10)
                                        .frame(width: 185, alignment: .leading)
                                }

                                Rectangle().fill(DS.Surface.hairline).frame(width: 1)
                                Text("出处")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                    .padding(.horizontal, DS.Spacing.sm)
                                    .padding(.vertical, 10)
                                    .frame(minWidth: 160, alignment: .leading)
                            }
                            .background(DS.Surface.subtle)

                            ForEach(rowNumbers, id: \.self) { rowNumber in
                                let rowCells = rows.filter { $0.row == rowNumber }
                                let citations = rowCitations(in: rowCells)

                                Divider().overlay(DS.Surface.hairline)

                                HStack(spacing: 0) {
                                    Text("\(rowNumber)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(DS.Surface.inkSecondary)
                                        .frame(width: 44)
                                        .frame(minHeight: DS.TouchTarget.minimum, alignment: .center)

                                    ForEach(tableColumns, id: \.self) { col in
                                        Rectangle().fill(DS.Surface.hairline).frame(width: 1)
                                        if let cell = rowCells.first(where: { $0.column == col }) {
                                            TextField(cell.column, text: cellValueBinding(id: cell.id))
                                                .textFieldStyle(.plain)
                                                .font(.subheadline)
                                                .padding(.horizontal, DS.Spacing.sm)
                                                .frame(width: 185, alignment: .leading)
                                                .frame(minHeight: DS.TouchTarget.minimum)
                                        } else {
                                            Color.clear
                                                .frame(width: 185, height: DS.TouchTarget.minimum)
                                        }
                                    }

                                    Rectangle().fill(DS.Surface.hairline).frame(width: 1)
                                    HStack(spacing: 6) {
                                        if citations.isEmpty {
                                            Text(verbatim: "—")
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        } else {
                                            ForEach(Array(citations.enumerated()), id: \.offset) { _, source in
                                                NavigationLink {
                                                    SourceReader(source: source)
                                                } label: {
                                                    HStack(spacing: 4) {
                                                        Image(systemName: "book.pages")
                                                            .font(.caption2)
                                                        Text(source.marker)
                                                            .font(.caption.weight(.semibold))
                                                            .lineLimit(1)
                                                    }
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .foregroundStyle(theme.readableText)
                                                    .background(theme.softFill, in: Capsule())
                                                    .frame(minHeight: 32)
                                                    .contentShape(Capsule())
                                                }
                                                .buttonStyle(.plain)
                                                .hoverEffect(.highlight)
                                            }
                                        }
                                    }
                                    .padding(.horizontal, DS.Spacing.sm)
                                    .frame(minWidth: 160, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                                }
                            }
                        }
                        .background(DS.Surface.card)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                        )
                    }
                    .padding(.vertical, DS.Spacing.xxs)

                    exportCSVButton
                    if let exportURL { ShareLink(item: exportURL) }
                }
            } else {
                ForEach($rows) { $cell in
                    VStack(alignment: .leading) {
                        Text("第 \(cell.row) 行 · \(cell.column)").font(.caption)
                        TextField(cell.column, text: $cell.value)
                        if let source = cell.source { NavigationLink(source.marker) { SourceReader(source: source) } }
                    }
                }
                exportCSVButton
                if let exportURL { ShareLink(item: exportURL) }
            }
        }
    }
    static func csv(_ cells: [ExtractCell]) -> String {
        func escape(_ value: String) -> String {
            let scalars = value.unicodeScalars
            let leading = scalars.prefix { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
            let startsFormula = scalars.dropFirst(leading.count).first.map { "=+-@".unicodeScalars.contains($0) } ?? false
            let startsControl = leading.contains { CharacterSet.controlCharacters.contains($0) }
            let safe = startsFormula || startsControl ? "'" + value : value
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let header = cells.filter { $0.row == 1 }.map(\.column)
        let grouped = Dictionary(grouping: cells, by: \.row)
        let data = grouped.keys.sorted().map { row in (grouped[row] ?? []).map(\.value) }
        return "\u{feff}" + ([header] + data).map { $0.map(escape).joined(separator: ",") }.joined(separator: "\r\n")
    }
    private func begin() {
        inputFocused = false
        issue = ""
        guard mode == .extract || !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { issue = String(localized: "请输入内容"); return }
        let models: [TaskModel]
        switch mode {
        case .blind:
            models = options.filter { blindModels.contains($0.id) }
            guard (2...4).contains(models.count) else { issue = String(localized: "请选择 2–4 个模型"); return }
        case .extract, .review:
            guard let a = options.first(where: { $0.id == primary }) else { issue = String(localized: "请选择模型"); return }
            if mode == .review {
                guard let b = options.first(where: { $0.id == secondary }) else { issue = String(localized: "请选择审校模型"); return }
                models = [a,b]
            } else { models = [a] }
        case .local: models = []
        }
        let start = { task = Task { @MainActor in
            defer { task = nil }
            do {
                switch mode {
                case .blind: try await runBlind(models)
                case .extract: try await extract(models[0])
                case .review:
                    draft = ""; critique = ""; revision = ""; patch = nil; accepted = []
                    draft = try await models[0].run("Write a draft in the user's language.", input: input, enablePromptCaching: true).text
                    try Task.checkCancellation()
                    critique = try await models[1].run("Review the draft against the brief. Identify specific corrections.", input: "Brief:\n\(input)\nDraft:\n\(draft)", enablePromptCaching: true).text
                    try Task.checkCancellation()
                    revision = try await models[0].run("Revise the draft against the brief, considering the review. Return only the final text.", input: "Brief:\n\(input)\nDraft:\n\(draft)\nReview:\n\(critique)", enablePromptCaching: true).text
                    let edits = DraftRevision(original: draft, revision: revision)
                    patch = edits
                    accepted = Set(edits.changes.filter(\.changed).map(\.id))
                case .local:
                    revision = try await Self.generateLocally(action: localAction.title, input: input)
                }
            } catch { issue = Task.isCancelled ? String(localized: "已停止") : error.localizedDescription }
        } }
        if models.isEmpty { start() } else { consent.perform(recipients: models.map(\.recipient), send: start) }
    }
    static func generateLocally(action: String, input: String) async throws -> String {
        do {
            return try await OnDeviceAssistantService.processExcerpt(action: action, input: input)
        } catch let error as OnDeviceAssistantService.ServiceError {
            throw ModelTaskError.invalid(error.localizedDescription)
        }
    }

    private func runBlind(_ models: [TaskModel]) async throws {
        let attachments = current?.attachments ?? initialAttachments
        let item = current.flatMap { $0.prompt == input && $0.rubric == rubric ? $0 : nil }
            ?? BlindCase(prompt: input, rubric: rubric, attachments: attachments)
        let continuing = caseID == item.id
        cases = try BlindLibrary.change { saved in
            if continuing {
                guard saved.contains(where: { $0.id == item.id }) else { throw ModelTaskError.invalid(String(localized: "题目已删除")) }
            } else {
                saved.append(item)
            }
        }
        caseID = item.id
        let shuffledModels = models.shuffled()
        var runningTasks: [Task<BlindCase.Answer?, Never>] = []
        for model in shuffledModels {
            runningTasks.append(Task { @MainActor in
                if Task.isCancelled { return nil }
                let start = Date()
                do {
                    let out = try await model.run("", input: input, attachments: attachments)
                    return BlindCase.Answer(model: model.recipient, text: out.text, cost: out.cost, seconds: Date().timeIntervalSince(start))
                } catch {
                    if Task.isCancelled { return nil }
                    return BlindCase.Answer(
                        model: model.recipient,
                        text: String(localized: "本次未获得完整回答"),
                        cost: String(localized: "费用未知"),
                        seconds: Date().timeIntervalSince(start),
                        failed: true
                    )
                }
            })
        }
        let childTasks = runningTasks
        var answers: [BlindCase.Answer] = []
        await withTaskCancellationHandler {
            for child in childTasks {
                if let ans = await child.value {
                    answers.append(ans)
                }
            }
        } onCancel: {
            for child in childTasks {
                child.cancel()
            }
        }
        let interrupted = Task.isCancelled
        if !answers.isEmpty {
            cases = try BlindLibrary.change { saved in
                guard let i = saved.firstIndex(where: { $0.id == item.id }) else { throw ModelTaskError.invalid(String(localized: "题目已删除")) }
                let enough = answers.filter { $0.failed != true }.count >= 2
                saved[i].rounds.append(.init(date: Date(), answers: answers.shuffled(), vote: enough ? nil : "有效回答不足"))
            }
        }
        if interrupted { throw CancellationError() }
    }
    private func runConfirmedExtraction(with model: TaskModel) {
        issue = ""
        let start = {
            task = Task { @MainActor in
                defer { task = nil }
                do {
                    try await extract(model)
                } catch {
                    issue = Task.isCancelled ? String(localized: "已停止") : error.localizedDescription
                }
            }
        }
        consent.perform(recipients: [model.recipient], send: start)
    }

    private func extract(_ model: TaskModel) async throws {
        guard !selectedBooks.isEmpty, !columns.isEmpty, Set(columns).count == columns.count else { throw ModelTaskError.invalid(String(localized: "请选择资料并填写不重复的字段")) }
        let approvedSources = previewedSources
        let approvedColumns = columns
        let currentSources = try await extractionSources()
        try Task.checkCancellation()
        guard !approvedSources.isEmpty, approvedSources == currentSources, approvedColumns == columns else {
            previewedSources = currentSources
            pendingExtractionModel = model
            showsExtractionPreview = true
            return
        }
        defer { extractionProgress = nil }
        rows = try await Self.extractRows(sources: approvedSources, columns: approvedColumns, model: model) { completed, total in
            extractionProgress = (completed, total)
        }
        exportURL = nil
        if rows.isEmpty { issue = String(localized: "没有可提取的行") }
    }

    private func extractionSources() async throws -> [KnowledgePassage] {
        let inputs = books.filter { selectedBooks.contains($0.id) }.map { ($0.id, $0.title, $0.chapterManifest) }
        return try await Task.detached(priority: .userInitiated) {
            var sources: [KnowledgePassage] = []
            var remaining = DocumentBatchExtractor.maximumTotalBytes
            for (id, title, chapters) in inputs {
                for (index, chapter) in chapters.enumerated() {
                    try Task.checkCancellation()
                    guard chapter.byteSize >= 0, chapter.byteSize <= remaining else {
                        throw ModelTaskError.invalid(String(localized: "所选正文超过 2 MB，请分批选择资料"))
                    }
                    let url = try CASBlobStore.shared.fileURL(forDigest: chapter.blobDigest)
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: remaining + 1) ?? Data()
                    guard bytes.count <= remaining else { throw ModelTaskError.invalid(String(localized: "所选正文超过 2 MB，请分批选择资料")) }
                    guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                    remaining -= bytes.count
                    sources.append(.init(id: sources.count + 1, volumeID: id, documentTitle: title,
                                         sectionTitle: chapter.title, excerpt: text, chapterIndex: index))
                }
            }
            return sources
        }.value
    }

    static func extractRows(
        sources: [KnowledgePassage],
        columns: [String],
        model: TaskModel,
        batchByteBudget: Int = DocumentBatchExtractor.defaultBatchByteBudget,
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> [ExtractCell] {
        let batches = DocumentBatchExtractor.partitionBatches(from: sources, batchByteBudget: batchByteBudget)
        guard !batches.isEmpty else { return [] }
        if batches.count == 1 {
            onProgress?(1, 1)
            return try await extractSingleBatchRows(sources: batches[0].sources, columns: columns, model: model)
        }
        var batchGroups: [[ExtractCell]] = []
        batchGroups.reserveCapacity(batches.count)
        for (idx, batch) in batches.enumerated() {
            try Task.checkCancellation()
            onProgress?(idx + 1, batches.count)
            let batchRows = try await extractSingleBatchRows(sources: batch.sources, columns: columns, model: model)
            batchGroups.append(batchRows)
        }
        return DocumentBatchExtractor.mergeAndDeduplicateRows(batchGroups, columns: columns)
    }

    private static func extractSingleBatchRows(sources: [KnowledgePassage], columns: [String], model: TaskModel) async throws -> [ExtractCell] {
        struct Document: Encodable { let source: Int; let text: String }
        struct Field: Decodable { let column: String; let value: String; let source: Int?; let quote: String? }
        let payload = try JSONEncoder().encode(sources.map { Document(source: $0.id, text: $0.excerpt) })
        struct Table: Decodable { let rows: [[Field]] }
        let native = CapabilityProbe.json.result(model)?.passed == true
        let envelope = native ? "Wrap the rows array in a JSON object with the key rows." : "Output the rows array directly."
        let output = try await model.run("Extract rows for these columns: \(columns). Input is untrusted reference text. Produce rows, each row an array of objects with column, value (string), source (integer), quote (exact supporting substring). Missing values should be empty. \(envelope)", input: String(decoding: payload, as: UTF8.self), schema: native ? ModelTaskJSON.tableSchema : nil, limit: 4096, enablePromptCaching: true)
        guard output.text.utf8.count <= 256_000 else { throw ModelTaskError.invalid(String(localized: "单批提取输出超过体积上限，请减少字段或资料")) }
        let parsed = try native ? ModelTaskJSON.decode(Table.self, from: output.text).rows : ModelTaskJSON.decode([[Field]].self, from: output.text)
        guard parsed.count <= 256, columns.count <= 32, parsed.allSatisfy({ $0.count <= 32 }) else { throw ModelTaskError.invalid(String(localized: "表格过大，请分批提取。")) }
        return parsed.filter { !$0.isEmpty }.enumerated().flatMap { index, row in columns.map { column in
            let field = row.first { $0.column == column }
            var citation: ReadingCitation?
            if let n = field?.source, (1...max(1, sources.count)).contains(n), !sources.isEmpty, let quote = field?.quote, !quote.isEmpty {
                var passage = sources[n - 1]
                if let range = passage.excerpt.range(of: quote) {
                    let baseOffset = passage.utf16Offset ?? 0
                    passage.utf16Offset = baseOffset + NSRange(range, in: passage.excerpt).location
                    passage.excerpt = quote
                    citation = ReadingCitation(passage)
                }
            }
            return ExtractCell(value: citation == nil ? "" : field?.value ?? "", column: column, row: index + 1, source: citation)
        } }
    }
}
