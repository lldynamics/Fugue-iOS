import SwiftUI

extension DocumentComparison {
    /// Keep blank lines and the final line break. No book, index or model is used.
    @concurrent static func compareText(_ current: String, with candidate: String) async throws -> Result {
        let id = UUID()
        func rows(_ text: String) throws -> [ReadingCitation] {
            guard text.utf8.count <= maximumBytes else { throw Failure.tooLarge }
            let lines = text.split(maxSplits: maximumLines, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard lines.count <= maximumLines else { throw Failure.tooLarge }
            return lines.enumerated().map { number, line in
                ReadingCitation(KnowledgePassage(id: number + 1, volumeID: id, documentTitle: "",
                                                  sectionTitle: "", excerpt: String(line), chapterIndex: 0, utf16Offset: 0))
            }
        }
        return try compare(before: rows(current), after: rows(candidate))
    }
}

struct DocumentVersionHistory: View {
    let versions: [String]
    let current: String
    let restore: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(versions.indices.reversed(), id: \.self) { index in
                let old = versions[index]
                NavigationLink {
                    VersionPreview(current: current, old: old, restore: restore)
                } label: {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        Text("旧版 \(index + 1) · \(old.count) 字").font(.subheadline.weight(.medium))
                        Text(verbatim: old).lineLimit(2).font(.callout).foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
                .accessibilityIdentifier("documents.version.\(index)")
            }
            .navigationTitle("版本历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

private struct VersionPreview: View {
    let current: String
    let old: String
    let restore: (String) -> Void
    @State private var result: DocumentComparison.Result?
    @State private var tooLarge = false
    @State private var mode = 0
    @State private var confirm = false

    var body: some View {
        VStack {
            Picker("查看版本", selection: $mode) {
                Text("差异").tag(0)
                Text("当前正文").tag(1)
                Text("旧版正文").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            if mode != 0 {
                ScrollView {
                    Text(verbatim: mode == 1 ? current : old)
                        .frame(maxWidth: .infinity, alignment: .leading).padding().textSelection(.enabled)
                }
            } else if let result {
                List {
                    Text("恢复后将新增 \(result.added) 行，修改 \(result.modified) 行，删除 \(result.removed) 行。")
                        .font(.subheadline)
                        .accessibilityIdentifier("documents.diff")
                    ForEach(result.changes) { change in
                        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                            if let before = change.before {
                                Label("当前正文", systemImage: "minus.circle").font(.caption).foregroundStyle(DS.StatusText.error)
                                Text(verbatim: before.excerpt)
                            }
                            if let after = change.after {
                                Label("旧版正文", systemImage: "plus.circle").font(.caption).foregroundStyle(DS.StatusText.success)
                                Text(verbatim: after.excerpt)
                            }
                            if change.shortened { Text("仅显示差异附近的文字").font(.footnote).foregroundStyle(.secondary) }
                        }.textSelection(.enabled)
                    }
                }
            } else if tooLarge {
                ContentUnavailableView("内容较长，请切换正文对照", systemImage: "doc.on.doc")
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .navigationTitle("恢复预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("恢复") { confirm = true }
                .disabled(current == old)
                .accessibilityIdentifier("documents.restore")
        }
        .confirmationDialog("替换编辑区正文？保存后才会更新正式文档。", isPresented: $confirm, titleVisibility: .visible) {
            Button("恢复到编辑区") { restore(old) }
        }
        .task {
            do { result = try await DocumentComparison.compareText(current, with: old) }
            catch { if !Task.isCancelled { tooLarge = true } }
        }
    }
}

#Preview {
    DocumentVersionHistory(versions: ["雨停了。\n水位已经回落。"], current: "雨停了。\n水位仍在上升。") { _ in }
}
