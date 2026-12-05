import SwiftData
import SwiftUI
import UIKit

/// iPad ⌘K quick switcher across workspace spaces, conversations, bookshelf volumes,
/// assistant presets, friends, settings panels, and quick commands.
struct PadCommandPaletteSheet: View {
    let conversations: [Conversation]
    let books: [BookVolume]
    var presets: [AssistantPreset] = []
    let onSelectSpace: (WorkspaceNavigation.PadSpace) -> Void
    let onSelectConversation: (Conversation) -> Void
    let onOpenBook: (BookVolume) -> Void
    var onSelectPreset: ((AssistantPreset) -> Void)? = nil
    var onSelectPersona: ((PersonaProfile) -> Void)? = nil
    var onSelectSettingsDestination: ((PadSettingsSplitView.Destination) -> Void)? = nil
    let onCreateNewChat: () -> Void
    let onCreateArenaChat: () -> Void
    let onToggleInspector: () -> Void
    var onToggleSidebar: (() -> Void)? = nil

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
        case arenaChat
        case toggleInspector
        case toggleSidebar
        case newWindow

        var id: String { rawValue }

        var title: String {
            switch self {
            case .newChat: return String(localized: "新对话")
            case .arenaChat: return String(localized: "多模型对比")
            case .toggleInspector: return String(localized: "会话检视器")
            case .toggleSidebar: return String(localized: "切换边栏")
            case .newWindow: return String(localized: "新窗口")
            }
        }

        var keywords: String {
            switch self {
            case .newChat: return "new chat 新建 对话"
            case .arenaChat: return "arena compare 并发 对比"
            case .toggleInspector: return "inspector sidebar 检视器 右栏 上下文"
            case .toggleSidebar: return "sidebar 边栏 侧栏 折叠 展开"
            case .newWindow: return "window scene 多窗口 新窗 分屏"
            }
        }

        var symbol: String {
            switch self {
            case .newChat: return "square.and.pencil"
            case .arenaChat: return "square.split.2x1"
            case .toggleInspector: return "sidebar.right"
            case .toggleSidebar: return "sidebar.left"
            case .newWindow: return "uiwindow.split.2x1"
            }
        }

        var shortcut: String? {
            switch self {
            case .newChat: return "⌘N"
            case .arenaChat: return nil
            case .toggleInspector: return "⌘⌥I"
            case .toggleSidebar: return "⌘\\"
            case .newWindow: return "⌘⇧N"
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
        case preset(UUID)
        case persona(UUID)
        case settings(PadSettingsSplitView.Destination)

        var id: String {
            switch self {
            case .quickAction(let action): return "action.\(action.rawValue)"
            case .space(let space): return "space.\(space.id)"
            case .conversation(let id): return "conversation.\(id.uuidString)"
            case .book(let id): return "book.\(id.uuidString)"
            case .preset(let id): return "preset.\(id.uuidString)"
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
        if preferences.showsArena { actions.append(.arenaChat) }
        actions.append(.toggleInspector)
        if onToggleSidebar != nil { actions.append(.toggleSidebar) }
        if UIApplication.shared.supportsMultipleScenes { actions.append(.newWindow) }
        guard !trimmedQuery.isEmpty else { return actions }
        return actions.filter {
            $0.title.localizedStandardContains(trimmedQuery)
                || $0.keywords.localizedStandardContains(trimmedQuery)
        }
    }

    private var filteredSpaces: [WorkspaceNavigation.PadSpace] {
        var all: [WorkspaceNavigation.PadSpace] = [.chat, .bookshelf]
        if preferences.showsBookFriends { all.append(.friends) }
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

    private var filteredPresets: [AssistantPreset] {
        guard onSelectPreset != nil, !trimmedQuery.isEmpty else { return [] }
        return Array(presets.filter {
            $0.name.localizedStandardContains(trimmedQuery)
                || $0.subtitle.localizedStandardContains(trimmedQuery)
        }.prefix(5))
    }

    private var filteredPersonas: [PersonaProfile] {
        guard onSelectPersona != nil, preferences.showsBookFriends, !trimmedQuery.isEmpty else { return [] }
        return Array(personas.filter { profile in
            let member = try? profile.member()
            return profile.name.localizedStandardContains(trimmedQuery)
                || (member?.title.localizedStandardContains(trimmedQuery) ?? false)
        }.prefix(5))
    }

    private var filteredSettingsShortcuts: [SettingsShortcut] {
        guard onSelectSettingsDestination != nil, !trimmedQuery.isEmpty else { return [] }
        let catalog: [SettingsShortcut] = [
            SettingsShortcut(destination: .newChatDefaults, title: String(localized: "新对话默认设置"), keywords: "默认 模型 助手 default", symbol: "bubble.left.and.text.bubble.right"),
            SettingsShortcut(destination: .appearance, title: String(localized: "阅读与交互偏好"), keywords: "外观 主题 字体 衬线 极简 appearance theme font", symbol: "textformat.size"),
            SettingsShortcut(destination: .voice, title: String(localized: "语音转写与自然朗读"), keywords: "语音 朗读 TTS voice", symbol: "waveform"),
            SettingsShortcut(destination: .tokenSavings, title: String(localized: "Token 用量与节省"), keywords: "token 节省 缓存 cache", symbol: "slider.horizontal.3"),
            SettingsShortcut(destination: .webSearch, title: String(localized: "联网搜索"), keywords: "联网 搜索 tavily search", symbol: "globe"),
            SettingsShortcut(destination: .personalMemory, title: String(localized: "个人长期记忆"), keywords: "记忆 memory", symbol: "brain.head.profile"),
            SettingsShortcut(destination: .knowledgeSearch, title: String(localized: "全文检索与知识库索引"), keywords: "检索 索引 FTS index", symbol: "magnifyingglass.circle"),
            SettingsShortcut(destination: .backupAndPrivacy, title: String(localized: "导出与恢复备份"), keywords: "备份 导出 恢复 backup", symbol: "externaldrive.badge.timemachine"),
            SettingsShortcut(destination: .webDAV, title: String(localized: "WebDAV 加密云同步"), keywords: "webdav 云同步 sync", symbol: "icloud.and.arrow.up"),
            SettingsShortcut(destination: .privacyLock, title: String(localized: "隐私锁与防窥遮罩"), keywords: "隐私 锁 面容 faceid lock", symbol: "faceid")
        ]
        return Array(catalog.filter {
            $0.title.localizedStandardContains(trimmedQuery)
                || $0.keywords.localizedStandardContains(trimmedQuery)
        }.prefix(5))
    }

    private var selectableItems: [PaletteItem] {
        var items: [PaletteItem] = []
        items.append(contentsOf: filteredQuickActions.map { .quickAction($0) })
        items.append(contentsOf: filteredSpaces.map { .space($0) })
        items.append(contentsOf: filteredConversations.map { .conversation($0.id) })
        items.append(contentsOf: filteredBooks.map { .book($0.id) })
        items.append(contentsOf: filteredPresets.map { .preset($0.id) })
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
                    TextField("跳转对话、书架、助手、好友或设置…", text: $query)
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
                                        title: action.title,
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
                                    let isHighlighted = activeItem == chatItem
                                    Button {
                                        execute(chatItem)
                                    } label: {
                                        HStack(spacing: DS.Spacing.sm) {
                                            AssistantEmojiIcon(emoji: chat.assistantEmoji, font: .subheadline)
                                                .frame(width: 28, height: 28)
                                                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(verbatim: ChatDraftStore.shared.previews[chat.id]?.heading(for: chat) ?? chat.title)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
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
                                            }
                                            Spacer()
                                            Text(chat.updatedAt, style: .relative)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)
                                    .contextMenu {
                                        if UIApplication.shared.supportsMultipleScenes {
                                            Button {
                                                openInNewWindow(chatItem)
                                            } label: {
                                                Label("在新窗口中打开", systemImage: "uiwindow.split.2x1")
                                            }
                                        }
                                    }
                                    .listRowBackground(isHighlighted ? theme.softFill : DS.Surface.card)
                                    .accessibilityIdentifier("commandPalette.conversation.\(chat.id)")
                                    .id(chatItem.id)
                                }
                            }
                        }

                        if !filteredBooks.isEmpty {
                            Section("书架") {
                                ForEach(filteredBooks) { book in
                                    let bookItem = PaletteItem.book(book.id)
                                    let isHighlighted = activeItem == bookItem
                                    Button {
                                        execute(bookItem)
                                    } label: {
                                        HStack(spacing: DS.Spacing.sm) {
                                            DSIconTile(systemImage: "text.book.closed.fill", tint: theme.readableText, size: 28, cornerRadius: DS.Radius.xs)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(verbatim: book.title)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Text("共 \(book.chapterTitles.count) 节")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Text("继续阅读")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(theme.readableText)
                                        }
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)
                                    .contextMenu {
                                        if UIApplication.shared.supportsMultipleScenes {
                                            Button {
                                                _ = openInNewWindow(bookItem)
                                            } label: {
                                                Label("在新窗口中打开阅读", systemImage: "uiwindow.split.2x1")
                                            }
                                        }
                                    }
                                    .listRowBackground(isHighlighted ? theme.softFill : DS.Surface.card)
                                    .id(bookItem.id)
                                }
                            }
                        }

                        if !filteredPresets.isEmpty {
                            Section("助手预设") {
                                ForEach(filteredPresets) { preset in
                                    let presetItem = PaletteItem.preset(preset.id)
                                    let isHighlighted = activeItem == presetItem
                                    Button {
                                        execute(presetItem)
                                    } label: {
                                        HStack(spacing: DS.Spacing.sm) {
                                            AssistantEmojiIcon(emoji: preset.iconEmoji, font: .subheadline)
                                                .frame(width: 28, height: 28)
                                                .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(verbatim: preset.name)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if !preset.subtitle.isEmpty {
                                                    Text(verbatim: preset.subtitle)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer()
                                            Text("对话")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(theme.readableText)
                                        }
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)
                                    .listRowBackground(isHighlighted ? theme.softFill : DS.Surface.card)
                                    .id(presetItem.id)
                                }
                            }
                        }

                        if !filteredPersonas.isEmpty {
                            Section("好友") {
                                ForEach(filteredPersonas) { profile in
                                    let personaItem = PaletteItem.persona(profile.id)
                                    let isHighlighted = activeItem == personaItem
                                    let member = try? profile.member()
                                    Button {
                                        execute(personaItem)
                                    } label: {
                                        HStack(spacing: DS.Spacing.sm) {
                                            if let member {
                                                PersonaAvatar(identity: PersonaByline(member), size: 28)
                                            } else {
                                                DSIconTile(systemImage: "person.fill", tint: theme.readableText, size: 28, cornerRadius: DS.Radius.xs)
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(verbatim: profile.name)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if let title = member?.title, !title.isEmpty {
                                                    Text(verbatim: title)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer()
                                            Text("私聊")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(theme.readableText)
                                        }
                                        .frame(minHeight: DS.TouchTarget.minimum)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)
                                    .listRowBackground(isHighlighted ? theme.softFill : DS.Surface.card)
                                    .id(personaItem.id)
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
        case .quickAction(.arenaChat):
            hasExecuted = true
            dismiss()
            onCreateArenaChat()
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
        case .preset(let id):
            guard let preset = filteredPresets.first(where: { $0.id == id })
                ?? presets.first(where: { $0.id == id }) else { return }
            hasExecuted = true
            dismiss()
            onSelectPreset?(preset)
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
