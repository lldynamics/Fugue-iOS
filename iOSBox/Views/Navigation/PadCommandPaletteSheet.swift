import SwiftData
import SwiftUI
import UIKit
import FuguePersistence

/// iPad ⌘K quick switcher across workspace spaces, conversations, bookshelf volumes,
/// friends, settings panels, and quick commands.
struct PadCommandPaletteSheet: View {
    let conversations: [Conversation]
    let books: [BookVolume]
    let onSelectSpace: (WorkspaceNavigation.PadSpace) -> Void
    let onSelectConversation: (Conversation) -> Void
    let onOpenBook: (BookVolume) -> Void
    var onSelectPersona: ((PersonaProfile) -> Void)? = nil
    var onSelectSettingsDestination: ((PadSettingsSplitView.Destination) -> Void)? = nil
    let onCreateNewChat: () -> Void
    let onToggleInspector: () -> Void
    var onToggleSidebar: (() -> Void)? = nil
    var onSwitchModel: (() -> Void)? = nil
    var onCopyLastReply: (() -> Void)? = nil
    var onRegenerateLastReply: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \PersonaProfile.name) private var personas: [PersonaProfile]
    @State private var query = ""
    @State private var highlightedIndex: Int = 0
    @State private var hasExecuted = false
    @State private var preferences = AppPreferences.shared
    @FocusState private var searchFocused: Bool

    private enum QuickAction: String, Identifiable, Equatable {
        case newChat
        case switchModel
        case toggleInspector
        case toggleSidebar
        case newWindow
        case copyLastReply
        case regenerateLastReply
        case toggleSimpleMode

        var id: String { rawValue }

        @MainActor
        func title(simpleDailyMode: Bool) -> String {
            switch self {
            case .newChat: return String(localized: "新对话")
            case .switchModel: return String(localized: "切换对话模型")
            case .toggleInspector: return String(localized: "会话检视器")
            case .toggleSidebar: return String(localized: "切换边栏")
            case .newWindow: return String(localized: "新窗口")
            case .copyLastReply: return String(localized: "复制最新回复")
            case .regenerateLastReply: return String(localized: "重答最新回复")
            case .toggleSimpleMode:
                return simpleDailyMode
                    ? String(localized: "退出极简日常模式")
                    : String(localized: "开启极简日常模式")
            }
        }

        var keywords: String {
            switch self {
            case .newChat: return "new chat 新建 对话"
            case .switchModel: return "model 模型 切换 换模型 switch"
            case .toggleInspector: return "inspector sidebar 检视器 右栏 上下文"
            case .toggleSidebar: return "sidebar 边栏 侧栏 折叠 展开"
            case .newWindow: return "window scene 多窗口 新窗 分屏"
            case .copyLastReply: return "copy 复制 最新 回复 reply markdown"
            case .regenerateLastReply: return "retry regenerate 重答 重新生成 最新 回复"
            case .toggleSimpleMode: return "simple 极简 模式 减法 界面"
            }
        }

        var symbol: String {
            switch self {
            case .newChat: return "square.and.pencil"
            case .switchModel: return "cpu"
            case .toggleInspector: return "sidebar.right"
            case .toggleSidebar: return "sidebar.left"
            case .newWindow: return "uiwindow.split.2x1"
            case .copyLastReply: return "doc.on.doc"
            case .regenerateLastReply: return "arrow.clockwise"
            case .toggleSimpleMode: return "sparkles.rectangle.stack"
            }
        }

        var shortcut: String? {
            switch self {
            case .newChat: return "⌘N"
            case .switchModel: return "⌘M"
            case .toggleInspector: return "⌘⌥I"
            case .toggleSidebar: return "⌘\\"
            case .newWindow: return "⌘⇧N"
            case .copyLastReply: return "⌘⇧C"
            case .regenerateLastReply: return "⌘R"
            case .toggleSimpleMode: return nil
            }
        }
    }

    private struct SettingsShortcut: Identifiable, Equatable {
        let destination: PadSettingsSplitView.Destination
        let title: String
        let keywords: String
        let symbol: String
        var id: PadSettingsSplitView.Destination { destination }
    }

    private enum PaletteItem: Identifiable, Equatable {
        case quickAction(QuickAction)
        case space(WorkspaceNavigation.PadSpace)
        case conversation(UUID)
        case book(UUID)
        case persona(UUID)
        case settings(PadSettingsSplitView.Destination)

        var id: String {
            switch self {
            case .quickAction(let action): return "action.\(action.rawValue)"
            case .space(let space): return "space.\(space.id)"
            case .conversation(let id): return "conversation.\(id.uuidString)"
            case .book(let id): return "book.\(id.uuidString)"
            case .persona(let id): return "persona.\(id.uuidString)"
            case .settings(let dest): return "settings.\(dest.hashValue)"
            }
        }
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredQuickActions: [QuickAction] {
        var actions: [QuickAction] = [.newChat]
        if onSwitchModel != nil { actions.append(.switchModel) }
        actions.append(.toggleInspector)
        if onToggleSidebar != nil { actions.append(.toggleSidebar) }
        if UIApplication.shared.supportsMultipleScenes { actions.append(.newWindow) }
        guard !trimmedQuery.isEmpty else { return actions }
        if onCopyLastReply != nil { actions.append(.copyLastReply) }
        if onRegenerateLastReply != nil { actions.append(.regenerateLastReply) }
        actions.append(.toggleSimpleMode)
        let simpleMode = preferences.simpleDailyMode
        return actions.filter {
            $0.title(simpleDailyMode: simpleMode).localizedStandardContains(trimmedQuery)
                || $0.keywords.localizedStandardContains(trimmedQuery)
        }
    }

    private var filteredSpaces: [WorkspaceNavigation.PadSpace] {
        var all: [WorkspaceNavigation.PadSpace] = [.chat, .bookshelf]
        if preferences.showsFriendsWorkspace { all.append(.friends) }
        all.append(.workshop)
        if preferences.showsUsageTab { all.append(.usage) }
        all.append(.settings)
        guard !trimmedQuery.isEmpty else { return all }
        return all.filter { $0.title.localizedStandardContains(trimmedQuery) }
    }

    private var filteredConversations: [Conversation] {
        let base = trimmedQuery.isEmpty
            ? Array(conversations.prefix(6))
            : Array(conversations.filter {
                $0.title.localizedStandardContains(trimmedQuery)
                    || ChatDraftStore.shared.previews[$0.id]?.matches(trimmedQuery, in: $0) == true
                    || ($0.folderTag?.localizedStandardContains(trimmedQuery) ?? false)
            }.prefix(8))
        return base
    }

    private var filteredBooks: [BookVolume] {
        let base = trimmedQuery.isEmpty
            ? Array(books.prefix(4))
            : Array(books.filter {
                $0.title.localizedStandardContains(trimmedQuery)
                    || $0.chapterTitles.contains(where: { $0.localizedStandardContains(trimmedQuery) })
            }.prefix(6))
        return base
    }

    private var filteredPersonas: [PersonaProfile] {
        guard onSelectPersona != nil, preferences.showsBookFriends, !trimmedQuery.isEmpty else { return [] }
        return Array(personas.filter { profile in
            let member = try? profile.member()
            return profile.name.localizedStandardContains(trimmedQuery)
                || (member?.title.localizedStandardContains(trimmedQuery) ?? false)
        }.prefix(5))
    }

    static func matchingSettingsItems(for query: String) -> [SettingsDirectory.Item] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let directory = SettingsDirectory(providers: [], searchText: trimmed)
        return Array((
            directory.chatAndDisplayItems
            + directory.usageAndBudgetItems
            + directory.advancedItems
            + directory.securityItems
        ).prefix(8))
    }

    private var filteredSettingsShortcuts: [SettingsShortcut] {
        guard onSelectSettingsDestination != nil else { return [] }
        return Self.matchingSettingsItems(for: trimmedQuery).map { item in
            SettingsShortcut(
                destination: item.destination,
                title: item.title,
                keywords: item.keywords,
                symbol: item.symbol
            )
        }
    }

    private var selectableItems: [PaletteItem] {
        var items: [PaletteItem] = []
        items.append(contentsOf: filteredQuickActions.map { .quickAction($0) })
        items.append(contentsOf: filteredSpaces.map { .space($0) })
        items.append(contentsOf: filteredConversations.map { .conversation($0.id) })
        items.append(contentsOf: filteredBooks.map { .book($0.id) })
        items.append(contentsOf: filteredPersonas.map { .persona($0.id) })
        items.append(contentsOf: filteredSettingsShortcuts.map { .settings($0.destination) })
        return items
    }

    private var activeItem: PaletteItem? {
        guard !selectableItems.isEmpty else { return nil }
        let clamped = min(max(0, highlightedIndex), selectableItems.count - 1)
        return selectableItems[clamped]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.readableText)
                    TextField("跳转对话、书架、好友或设置…", text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit {
                            if let active = activeItem {
                                execute(active)
                            }
                        }
                        .accessibilityIdentifier("commandPalette.search")
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityLabel("清除搜索")
                    }
                    Divider()
                        .frame(height: 18)
                    Button("关闭") { dismiss() }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minHeight: DS.TouchTarget.minimum)
                        .keyboardShortcut(.cancelAction)
                        .hoverEffect(.highlight)
                }
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.vertical, DS.Spacing.xs)
                .background(DS.Surface.card)

                Divider()

                ScrollViewReader { proxy in
                    List {
                        if !filteredQuickActions.isEmpty {
                            Section("快捷操作") {
                                ForEach(filteredQuickActions) { action in
                                    let item = PaletteItem.quickAction(action)
                                    commandRow(
                                        title: action.title(simpleDailyMode: preferences.simpleDailyMode),
                                        symbol: action.symbol,
                                        shortcut: action.shortcut,
                                        isHighlighted: activeItem == item
                                    ) {
                                        execute(item)
                                    }
                                    .id(item.id)
                                }
                            }
                        }

                        if !filteredSpaces.isEmpty {
                            Section("工作空间") {
                                ForEach(filteredSpaces) { space in
                                    let spaceItem = PaletteItem.space(space)
                                    commandRow(
                                        title: space.title,
                                        symbol: space.symbol,
                                        shortcut: shortcutHint(for: space),
                                        isHighlighted: activeItem == spaceItem
                                    ) {
                                        execute(spaceItem)
                                    }
                                    .contextMenu {
                                        if UIApplication.shared.supportsMultipleScenes {
                                            Button {
                                                openInNewWindow(spaceItem)
                                            } label: {
                                                Label("在新窗口中打开", systemImage: "uiwindow.split.2x1")
                                            }
                                        }
                                    }
                                    .id(spaceItem.id)
                                }
                            }
                        }

                        if !filteredConversations.isEmpty {
                            Section("最近对话") {
                                ForEach(filteredConversations) { chat in
                                    let chatItem = PaletteItem.conversation(chat.id)
                                    paletteItemRow(
                                        chatItem,
                                        title: ChatDraftStore.shared.previews[chat.id]?.heading(for: chat) ?? chat.title
                                    ) {
                                        AssistantEmojiIcon(emoji: chat.assistantEmoji, font: .subheadline)
                                            .frame(width: 28, height: 28)
                                            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                                    } subtitle: {
                                        if ChatDraftStore.shared.previews[chat.id]?.summary != nil {
                                            Text("草稿")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        if let tag = chat.folderTag, !tag.isEmpty {
                                            Text(verbatim: tag)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    } trailing: {
                                        Text(chat.updatedAt, style: .relative)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .contextMenu {
                                        if UIApplication.shared.supportsMultipleScenes {
                                            Button { openInNewWindow(chatItem) } label: {
                                                Label("在新窗口中打开", systemImage: "uiwindow.split.2x1")
                                            }
                                        }
                                    }
                                    .accessibilityIdentifier("commandPalette.conversation.\(chat.id)")
                                }
                            }
                        }

                        if !filteredBooks.isEmpty {
                            Section("书架") {
                                ForEach(filteredBooks) { book in
                                    let bookItem = PaletteItem.book(book.id)
                                    paletteItemRow(bookItem, title: book.title) {
                                        DSIconTile(systemImage: "text.book.closed.fill", tint: theme.readableText, size: 28, cornerRadius: DS.Radius.xs)
                                    } subtitle: {
                                        Text("共 \(book.chapterTitles.count) 节")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    } trailing: {
                                        Text("继续阅读")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(theme.readableText)
                                    }
                                    .contextMenu {
                                        if UIApplication.shared.supportsMultipleScenes {
                                            Button { _ = openInNewWindow(bookItem) } label: {
                                                Label("在新窗口中打开阅读", systemImage: "uiwindow.split.2x1")
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if !filteredPersonas.isEmpty {
                            Section("好友") {
                                ForEach(filteredPersonas) { profile in
                                    let member = try? profile.member()
                                    paletteItemRow(PaletteItem.persona(profile.id), title: profile.name) {
                                        if let member {
                                            PersonaAvatar(identity: PersonaByline(member), size: 28)
                                        } else {
                                            DSIconTile(systemImage: "person.fill", tint: theme.readableText, size: 28, cornerRadius: DS.Radius.xs)
                                        }
                                    } subtitle: {
                                        if let title = member?.title, !title.isEmpty {
                                            Text(verbatim: title)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    } trailing: {
                                        Text("私聊")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(theme.readableText)
                                    }
                                }
                            }
                        }

                        if !filteredSettingsShortcuts.isEmpty {
                            Section("设置") {
                                ForEach(filteredSettingsShortcuts) { shortcut in
                                    let settingsItem = PaletteItem.settings(shortcut.destination)
                                    commandRow(
                                        title: shortcut.title,
                                        symbol: shortcut.symbol,
                                        shortcut: nil,
                                        isHighlighted: activeItem == settingsItem
                                    ) {
                                        execute(settingsItem)
                                    }
                                    .id(settingsItem.id)
                                }
                            }
                        }

                        if selectableItems.isEmpty {
                            ContentUnavailableView.search(text: trimmedQuery)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .listSectionSpacing(.compact)
                    .scrollContentBackground(.hidden)
                    .background(DS.Surface.grouped)
                    .onChange(of: highlightedIndex) { _, _ in
                        if let active = activeItem {
                            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.15)) {
                                proxy.scrollTo(active.id)
                            }
                        }
                    }
                }

                Divider()
                HStack(spacing: DS.Spacing.md) {
                    Text("↑↓ 选择")
                    Text("↩ 打开")
                    if UIApplication.shared.supportsMultipleScenes {
                        Text("⌘↩ 新窗口打开")
                    }
                    Spacer()
                    Text("Esc 关闭")
                }
                .font(.caption2.monospaced())
                .foregroundStyle(DS.Surface.inkSecondary)
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.vertical, DS.Spacing.xs)
                .background(DS.Surface.card)
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { searchFocused = true }
            .onChange(of: trimmedQuery) { _, _ in
                highlightedIndex = 0
            }
            .onKeyPress(.downArrow) {
                guard !selectableItems.isEmpty else { return .ignored }
                let current = min(max(0, highlightedIndex), selectableItems.count - 1)
                highlightedIndex = (current + 1) % selectableItems.count
                return .handled
            }
            .onKeyPress(.upArrow) {
                guard !selectableItems.isEmpty else { return .ignored }
                let current = min(max(0, highlightedIndex), selectableItems.count - 1)
                highlightedIndex = (current - 1 + selectableItems.count) % selectableItems.count
                return .handled
            }
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard let active = activeItem else { return .ignored }
                if press.modifiers.contains(.command), UIApplication.shared.supportsMultipleScenes {
                    if openInNewWindow(active) {
                        return .handled
                    }
                }
                execute(active)
                return .handled
            }
            .onKeyPress(.escape) {
                dismiss()
                return .handled
            }
        }
        .presentationSizing(.form)
    }

    @discardableResult
    private func openInNewWindow(_ item: PaletteItem) -> Bool {
        guard !hasExecuted, UIApplication.shared.supportsMultipleScenes else { return false }
        switch item {
        case .space(let space):
            hasExecuted = true
            dismiss()
            WorkspaceNavigation.requestNewWindow(padSpace: space, title: space.title)
            return true
        case .conversation(let id):
            guard let chat = filteredConversations.first(where: { $0.id == id })
                ?? conversations.first(where: { $0.id == id }) else { return false }
            hasExecuted = true
            dismiss()
            WorkspaceNavigation.requestNewWindow(conversationID: chat.id, padSpace: .chat, title: chat.title)
            return true
        case .book(let id):
            guard let book = filteredBooks.first(where: { $0.id == id })
                ?? books.first(where: { $0.id == id }) else { return false }
            let companionID = conversations.first(where: { $0.isCompanion(for: book.id) })?.id
            let savedChapter = try? ShelfReadingState.find(book.id, in: modelContext)?.chapter
            hasExecuted = true
            dismiss()
            if !SceneWindowCoordinator.shared.activateExistingReaderWindow(forBookVolumeID: book.id) {
                openWindow(
                    id: SceneWindowID.reader,
                    value: ReaderWindowPayload(
                        volumeID: book.id,
                        initialChapter: savedChapter,
                        sourceConversationID: companionID
                    )
                )
            }
            return true
        default:
            return false
        }
    }

    private func execute(_ item: PaletteItem) {
        guard !hasExecuted else { return }
        switch item {
        case .quickAction(.newChat):
            hasExecuted = true
            dismiss()
            onCreateNewChat()
        case .quickAction(.switchModel):
            hasExecuted = true
            dismiss()
            onSwitchModel?()
        case .quickAction(.toggleInspector):
            hasExecuted = true
            dismiss()
            onToggleInspector()
        case .quickAction(.toggleSidebar):
            hasExecuted = true
            dismiss()
            onToggleSidebar?()
        case .quickAction(.newWindow):
            hasExecuted = true
            dismiss()
            WorkspaceNavigation.requestNewWindow(padSpace: .chat)
        case .quickAction(.copyLastReply):
            hasExecuted = true
            dismiss()
            onCopyLastReply?()
        case .quickAction(.regenerateLastReply):
            hasExecuted = true
            dismiss()
            onRegenerateLastReply?()
        case .quickAction(.toggleSimpleMode):
            hasExecuted = true
            preferences.simpleDailyMode.toggle()
            preferences.triggerSelectionHaptic()
            dismiss()
        case .space(let space):
            hasExecuted = true
            dismiss()
            onSelectSpace(space)
        case .conversation(let id):
            guard let chat = filteredConversations.first(where: { $0.id == id })
                ?? conversations.first(where: { $0.id == id }) else { return }
            hasExecuted = true
            dismiss()
            onSelectConversation(chat)
        case .book(let id):
            guard let book = filteredBooks.first(where: { $0.id == id })
                ?? books.first(where: { $0.id == id }) else { return }
            hasExecuted = true
            dismiss()
            onOpenBook(book)
        case .persona(let id):
            guard let profile = filteredPersonas.first(where: { $0.id == id })
                ?? personas.first(where: { $0.id == id }) else { return }
            hasExecuted = true
            dismiss()
            onSelectPersona?(profile)
        case .settings(let dest):
            hasExecuted = true
            dismiss()
            onSelectSettingsDestination?(dest)
        }
    }

    private func shortcutHint(for space: WorkspaceNavigation.PadSpace) -> String? {
        switch space {
        case .chat: return "⌘1"
        case .bookshelf: return "⌘2"
        case .friends: return "⌘3"
        case .workshop: return "⌘4"
        case .usage: return "⌘5"
        case .settings: return "⌘,"
        }
    }

    private func paletteItemRow<Leading: View, Subtitle: View, Trailing: View>(
        _ item: PaletteItem,
        title: String,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        Button {
            execute(item)
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                leading()
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    subtitle()
                }
                Spacer()
                trailing()
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        // Let List activate the entire result row, including the gap before its trailing text.
        .buttonStyle(.automatic)
        .listRowBackground(activeItem == item ? theme.softFill : DS.Surface.card)
        .id(item.id)
    }

    private func commandRow(
        title: String,
        symbol: String,
        shortcut: String?,
        isHighlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.readableText)
                    .frame(width: 24)
                Text(verbatim: title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                if let shortcut {
                    Text(verbatim: shortcut)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
        .listRowBackground(isHighlighted ? theme.softFill : DS.Surface.card)
    }
}
