import SwiftData
import SwiftUI

extension ConversationListView {
    @ViewBuilder
    func conversationSidebarContent(compact: Bool = false) -> some View {
        let tags = availableTags
        let filtered = filteredConversations
        let store = ChatDraftStore.shared
        let drafts = filtered.filter { store.previews[$0.id]?.summary != nil }.sorted {
            store.draftDates[$0.id, default: $0.updatedAt] > store.draftDates[$1.id, default: $1.updatedAt]
        }
        let draftIDs = Set(drafts.map(\.id))
        let pinned = filtered.filter { $0.isPinned && !draftIDs.contains($0.id) }
        let regular = filtered.filter { !$0.isPinned && !draftIDs.contains($0.id) }

        let list = List {
            if !compact && searchQuery.text.isEmpty {
                Section {
                    padSpaceSectionRows
                } header: {
                    Text("工作空间")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !searchQuery.text.isEmpty || !tags.isEmpty || showOnlyBookmarked || !bookmarkedConversationIDs.isEmpty || !conversations.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if !searchQuery.text.isEmpty {
                                ForEach(GlobalSearchScope.allCases) { scope in
                                    filterChip(title: scope.label, selected: searchScope == scope) {
                                        searchScope = scope
                                    }
                                }
                                if searchScope == .all || searchScope == .conversations {
                                    filterChip(title: String(localized: "含思考"), selected: searchIncludeReasoning) {
                                        searchIncludeReasoning.toggle()
                                    }
                                }
                            } else {
                                filterChip(title: String(localized: "全部"), selected: selectedFilterTag == nil && !showOnlyBookmarked) {
                                    selectedFilterTag = nil
                                    showOnlyBookmarked = false
                                }
                            }
                            if showOnlyBookmarked || !bookmarkedConversationIDs.isEmpty {
                                filterChip(title: String(localized: "含收藏"), selected: showOnlyBookmarked) {
                                    showOnlyBookmarked.toggle()
                                }
                            }
                            if !conversations.isEmpty && searchQuery.text.isEmpty {
                                filterChip(title: String(localized: "收藏夹"), selected: false) {
                                    showBookmarksHub = true
                                }
                            }
                            ForEach(tags, id: \.self) { tag in
                                filterChip(title: tag, selected: selectedFilterTag == tag) {
                                    selectedFilterTag = (selectedFilterTag == tag) ? nil : tag
                                }
                            }
                            if !conversations.isEmpty && searchQuery.text.isEmpty {
                                filterChip(
                                    title: isBatchSelecting ? String(localized: "完成") : String(localized: "批量管理"),
                                    selected: isBatchSelecting
                                ) {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        isBatchSelecting.toggle()
                                        batchSelectedIDs.removeAll()
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 4, trailing: 14))
                .listRowBackground(Color.clear)
            }

            if searchQuery.text.isEmpty {
                if !drafts.isEmpty {
                    Section("草稿") {
                        ForEach(drafts) { conv in conversationRow(conv, compact: compact) }
                    }
                }
                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { conv in conversationRow(conv, compact: compact) }
                    } header: {
                        Text("置顶对话")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
                ForEach(ConversationTimeBucket.group(regular, date: \.updatedAt), id: \.bucket) { group in
                    Section {
                        ForEach(group.items) { conv in conversationRow(conv, compact: compact) }
                    } header: {
                        Text(group.bucket.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
            } else {
                ConversationSearchResults(
                    conversations: conversations,
                    query: searchQuery,
                    session: historySearch,
                    retry: { searchRevision += 1 },
                    onSelectConversation: { conv in
                        openConversation(conv)
                    },
                    onSelectRoute: openSearchRoute,
                    onSelectBookHit: { hit in
                        selectedBookSearchHit = hit
                    }
                )
            }
        }

        Group {
            if compact { list.listStyle(.plain) }
            else { list.listStyle(.sidebar) }
        }
        .accessibilityIdentifier("chat.history.list")
        .scrollContentBackground(.hidden)
        .background(compact ? DS.Surface.canvas : DS.Surface.drawer)
        .task(id: SearchRefresh(query: searchQuery, revision: searchRevision)) {
            await historySearch.update(searchQuery, in: modelContext.container)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await store.loadInboxPreviews() }
        }
        .searchable(text: $searchText, isPresented: $historySearchPresented,
                    placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索对话与书架")
        .safeAreaInset(edge: .bottom) {
            if isBatchSelecting {
                batchActionBar
            }
        }
        .alert("批量设置标签", isPresented: $showBatchTagAlert) {
            TextField("标签名称（留空清除）", text: $batchTagDraft)
            Button("取消", role: .cancel) { batchTagDraft = "" }
            Button("应用") { applyBatchTag() }
        } message: {
            Text("将为已选择的 \(batchSelectedIDs.count) 段对话设置分组标签。")
        }
        .confirmationDialog(
            "确定删除已选择的 \(batchSelectedIDs.count) 段对话？",
            isPresented: $showBatchDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("全部删除", role: .destructive) { deleteBatchSelected() }
            Button("立即永久删除", role: .destructive) { deleteBatchSelected(allowUndo: false) }
            Button("取消", role: .cancel) {}
        }
    }

    private func filterChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? theme.solidForeground : .primary)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, 7)
                .background(
                    selected ? theme.solidFill : DS.Surface.card,
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(selected ? Color.clear : DS.Surface.hairline, lineWidth: 1)
                )
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func conversationPreview(_ conv: Conversation, font: Font = .caption) -> some View {
        HStack(spacing: 6) {
            if let summary = ChatDraftStore.shared.previews[conv.id]?.summary {
                Text("草稿").fontWeight(.semibold).foregroundStyle(theme.readableText).fixedSize()
                Text(verbatim: summary).foregroundStyle(DS.Surface.inkSecondary)
            } else if conv.messageCount > 0 {
                let preview = conv.lastMessagePreview.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackText: String = {
                    if !preview.isEmpty { return preview }
                    if ChatEngine.shared.isGenerating(in: conv.id) { return String(localized: "正在生成…") }
                    return conv.attachmentCount > 0 ? String(localized: "[附件消息]") : ""
                }()
                if !fallbackText.isEmpty {
                    Text(verbatim: fallbackText)
                        .foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("点击开始对话")
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            } else if conv.isGroupMode {
                let members = conv.groupMembers
                if !members.isEmpty {
                    let names = members.map(\.name).joined(separator: String(localized: "、"))
                    Text("\(members.count) 位成员：\(names)")
                        .foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("点击开始对话")
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            } else if let target = conv.primaryTarget {
                Text("\(target.providerName) · \(target.modelDisplayName)")
                    .foregroundStyle(DS.Surface.inkSecondary)
            } else {
                Text("点击开始对话")
                    .foregroundStyle(DS.Surface.inkSecondary)
            }
        }
        .font(font)
        .lineLimit(1)
    }

    @ViewBuilder
    private func conversationRow(_ conv: Conversation, compact: Bool = false) -> some View {
        let isSelected = (usesPhoneWorkspace || activePadSpace == .chat) && (splitSelection ?? landingDraft)?.id == conv.id && splitSearchRoute == nil
        let rowBody = HStack(spacing: DS.Spacing.sm) {
            if compact {
                let symbol = conv.isArenaMode ? "arrow.left.arrow.right" : (conv.isGroupMode ? "person.2" : "doc.text")
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(theme.readableText)
                    .frame(width: 30)
                    .accessibilityHidden(true)
            } else {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isSelected ? theme.solidFill : Color.clear)
                    .frame(width: 3, height: 28)
                    .accessibilityHidden(true)
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                        .fill(isSelected ? theme.softFill : DS.Surface.subtle)
                        .frame(width: 36, height: 36)
                    AssistantEmojiIcon(emoji: conv.assistantEmoji, font: .subheadline)
                        .frame(width: 36, height: 36)
                }
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                if dynamicTypeSize.isAccessibilitySize {
                    Text(conv.title)
                        .font(.body.weight(isSelected ? .semibold : .medium))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    if conv.isGroupMode || conv.isArenaMode || !(conv.folderTag ?? "").isEmpty {
                        HStack(spacing: DS.Spacing.xs) { conversationBadges(conv) }
                    }
                    Text(conv.updatedAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    HStack(spacing: DS.Spacing.xs) {
                        Text(conv.title)
                            .font((compact ? Font.body : .subheadline).weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        conversationBadges(conv)
                        Spacer(minLength: 4)
                        if conv.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(theme.readableText)
                        } else {
                            Text(conv.updatedAt, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                }

                conversationPreview(conv)
            }
            .frame(maxWidth: compact ? .infinity : nil, alignment: .leading)
            if compact && !isBatchSelecting {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, compact ? DS.Spacing.xs : 0)
        .frame(minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())

        Group {
            if isBatchSelecting {
                let checked = batchSelectedIDs.contains(conv.id)
                Button {
                    if checked {
                        batchSelectedIDs.remove(conv.id)
                    } else {
                        batchSelectedIDs.insert(conv.id)
                    }
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(checked ? theme.readableText : .secondary)
                        rowBody
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    preferences.triggerSelectionHaptic()
                    openConversation(conv)
                } label: {
                    rowBody
                }
                .buttonStyle(.plain)
                .listRowBackground(
                    RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                        .fill(isSelected ? theme.softFill : (compact ? DS.Surface.canvas : DS.Surface.card))
                        .padding(.vertical, compact ? 0 : 2)
                )
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await ChatDraftStore.shared.loadPreview(for: conv.id) }
        }
        .contextMenu {
            Button {
                conv.setPinned(!conv.isPinned)
                try? modelContext.save()
            } label: {
                Label(conv.isPinned ? String(localized: "取消置顶") : String(localized: "置顶"), systemImage: conv.isPinned ? "pin.slash" : "pin.fill")
            }

            Button {
                tagDraft = conv.folderTag ?? ""
                tagEditingConversation = conv
            } label: {
                Label("设置分组标签", systemImage: "tag")
            }

            Divider()

            Button(role: .destructive) {
                pendingDeletion = conv
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                conv.setPinned(!conv.isPinned)
                try? modelContext.save()
            } label: {
                Label(conv.isPinned ? String(localized: "取消置顶") : String(localized: "置顶"), systemImage: conv.isPinned ? "pin.slash" : "pin.fill")
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                pendingDeletion = conv
            } label: {
                Label("删除", systemImage: "trash")
            }

            Button {
                tagDraft = conv.folderTag ?? ""
                tagEditingConversation = conv
            } label: {
                Label("标签", systemImage: "tag")
            }
            .tint(.indigo)
        }
    }

    @ViewBuilder
    private func conversationBadges(_ conv: Conversation) -> some View {
        if conv.isGroupMode {
            DSBadge(text: String(localized: "群聊"), style: .tinted(.indigo))
        } else if conv.isArenaMode {
            DSBadge(text: String(localized: "对比"), style: .accent(theme))
        }
        if let tag = conv.folderTag, !tag.isEmpty {
            DSBadge(text: tag, style: .neutral)
        }
    }

    private var batchActionBar: some View {
        HStack(spacing: DS.Spacing.sm) {
            Text("已选 \(batchSelectedIDs.count) 项")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button("批量标签") {
                batchTagDraft = ""
                showBatchTagAlert = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(batchSelectedIDs.isEmpty)

            Menu("批量导出") {
                Button {
                    exportBatchSelected(asPDF: false)
                } label: {
                    Label("导出为 Markdown", systemImage: "doc.text")
                }

                Button {
                    exportBatchSelected(asPDF: true)
                } label: {
                    Label("导出为 PDF", systemImage: "doc.richtext")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(batchSelectedIDs.isEmpty)

            Button("删除 (\(batchSelectedIDs.count))", role: .destructive) {
                showBatchDeleteConfirm = true
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .disabled(batchSelectedIDs.isEmpty)
        }
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.vertical, DS.Spacing.sm)
        .background(DS.Surface.drawer)
    }

    private func exportBatchSelected(asPDF: Bool) {
        guard !batchSelectedIDs.isEmpty else { return }
        batchExportItem = BatchExportSelection(ids: batchSelectedIDs, asPDF: asPDF)
    }

    private func applyBatchTag() {
        let cleaned = batchTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = batchSelectedIDs
        for conv in conversations where ids.contains(conv.id) {
            conv.setFolderTag(cleaned.isEmpty ? nil : cleaned)
        }
        try? modelContext.save()
        batchTagDraft = ""
        isBatchSelecting = false
        batchSelectedIDs.removeAll()
    }

    private func deleteBatchSelected(allowUndo: Bool = true) {
        let targets = conversations.filter { batchSelectedIDs.contains($0.id) }
        isBatchSelecting = false
        batchSelectedIDs.removeAll()
        deleteConversations(targets, allowUndo: allowUndo)
    }
}
