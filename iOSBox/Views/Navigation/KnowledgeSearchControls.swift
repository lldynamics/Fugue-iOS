import SwiftUI

struct KnowledgeScopePicker: View {
    @Binding var filter: Int
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale

    private var scopes: [String] {
        [String(localized: "全部"), String(localized: "对话"), String(localized: "书架"),
         String(localized: "已保存"), String(localized: "项目笔记"), String(localized: "阶段总结"),
         String(localized: "成果文档"), String(localized: "实时通话")]
    }

    var body: some View {
        let names = scopes
        let compact = !typeSize.isAccessibilitySize && locale.language.languageCode != .english && (0...3).contains(filter)
        HStack(spacing: DS.Spacing.xs) {
            if compact {
                Picker("搜索范围", selection: $filter) {
                    ForEach([0, 2, 3, 1], id: \.self) { index in Text(verbatim: names[index]).tag(index) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("library.search.scope")
            }
            Menu {
                ForEach((compact ? 4 : 0)..<names.count, id: \.self) { index in
                    Button { filter = index } label: {
                        if filter == index {
                            Label { Text(verbatim: names[index]) } icon: { Image(systemName: "checkmark") }
                        } else { Text(verbatim: names[index]) }
                    }
                }
            } label: {
                if compact {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                        .accessibilityLabel("更多搜索范围")
                } else {
                    LabeledContent("搜索范围") {
                        Text(verbatim: names.indices.contains(filter) ? names[filter] : names[0])
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .frame(minHeight: 44)
                }
            }
            .accessibilityIdentifier("library.find.scopeMenu")
        }
        .buttonStyle(.borderless)
        .listRowBackground(DS.Surface.card)
    }
}

struct KnowledgeSelectionReview: View {
    @Binding var items: [KnowledgeMatch]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(items) { item in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            Text(verbatim: item.title).font(.headline)
                            Text(verbatim: item.previewText).font(.callout).textSelection(.enabled)
                        }
                        Spacer()
                        Button {
                            items.removeAll { $0.id == item.id }
                            if items.isEmpty { dismiss() }
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("取消选择")
                        .accessibilityValue(Text(verbatim: item.title))
                        .accessibilityIdentifier("library.find.remove")
                    }
                }
                .onMove { items.move(fromOffsets: $0, toOffset: $1) }
            }
            .navigationTitle("已选资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}
