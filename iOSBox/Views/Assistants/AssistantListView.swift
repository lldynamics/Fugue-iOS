import SwiftUI
import SwiftData

struct AssistantListView: View {
    enum WorkshopSection: String, CaseIterable, Identifiable {
        case friends
        case books
        case presets
        case roundtables
        case study

        var id: String { rawValue }

        var title: String {
            switch self {
            case .friends: return String(localized: "好友")
            case .presets: return String(localized: "助手预设")
            case .roundtables: return String(localized: "圆桌")
            case .books: return String(localized: "书架")
            case .study: return String(localized: "学习")
            }
        }
    }

    @Binding var activeSection: WorkshopSection
    var onClose: (() -> Void)? = nil
    var onOpenSpace: ((WorkspaceNavigation.PadSpace) -> Void)? = nil
    var onStartChatWithPreset: (AssistantPreset) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \AssistantPreset.sortOrder) private var presets: [AssistantPreset]
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \PersonaProfile.name) private var profiles: [PersonaProfile]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query private var readingStates: [ShelfReadingState]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.editMode) private var editMode

    @State private var internalEditMode: EditMode = .inactive
    @State private var inviting: Conversation?
    @State private var invitedProfile: GroupMember?
    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var editingPreset: AssistantPreset?
    @State private var showCreateSheet = false
    @State private var showGroupSetup = false
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var startingLibraryDiscussion = false
    @State private var createdLibraryChatID: UUID?
    @State private var showingReadingNotes = false
    @State private var bookToRemove: BookVolume?
    @State private var bookError: String?
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared
    @State private var showEnglishCoach = false
    @State private var activeMemorySubject: FriendMemorySubject?

    private var visibleSections: [WorkshopSection] {
        let sections = WorkshopSection.allCases.filter { section in
            switch section {
            case .friends: return onOpenSpace == nil && preferences.showsBookFriends
            case .books: return onOpenSpace == nil
            case .presets: return true
            case .roundtables: return preferences.showsGroupChat
            case .study: return preferences.showsEnglishCoach
            }
        }
        return sections.isEmpty ? [.presets, .books] : sections
    }

    private var effectiveEditMode: Binding<EditMode> {
        editMode ?? $internalEditMode
    }

    private var usesPadCardStage: Bool {
        onOpenSpace != nil
            && horizontalSizeClass == .regular
            && effectiveEditMode.wrappedValue.isEditing != true
            && !dynamicTypeSize.isAccessibilitySize
            && (activeSection == .presets || activeSection == .roundtables)
    }

    private var padGridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: DS.Spacing.lg, alignment: .top)]
    }

    private func reconcileVisibleSection() {
        if !visibleSections.contains(activeSection), let first = visibleSections.first {
            activeSection = first
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if activeSection == .study && preferences.showsEnglishCoach {
                    VStack(spacing: 0) {
                        adaptiveSectionPicker
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, DS.Spacing.lg)
                            .padding(.vertical, DS.Spacing.xs)
                            .background(DS.Surface.grouped)

                        EnglishCoachHubView(
                            embeddedInSplitWorkspace: true,
                            onOpenConversation: { exported in
                                openConversationInCurrentWindow(exported.id)
                                onOpenSpace?(.chat)
                                onClose?()
                            }
                        )
                    }
                } else if usesPadCardStage {
                    padWorkshopStage
                } else {
                    List {
                        Section {
                            adaptiveSectionPicker
                                .frame(maxWidth: .infinity)
                                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                                .listRowBackground(Color.clear)
                        }

                        if preferences.showsArena && onOpenSpace == nil {
                            NavigationLink { ArenaDecisionLibrary() } label: { Label("模型对比记录", systemImage: "checkmark.bubble") }
                        }
                        switch activeSection {
                        case .friends:
                            if EmptyFriendsView.isNeeded(profiles: profiles, conversations: conversations, showsGroupChat: false) {
                                EmptyFriendsView()
                                    .listRowBackground(Color.clear)
                            }
                            PersonaDirectorySection(
                                profiles: profiles,
                                invite: { invitedProfile = $0 },
                                allowsGroupInvitations: preferences.showsGroupChat,
                                onOpenMemory: { activeMemorySubject = $0 }
                            )
                            bookFriendsSection
                        case .presets:
                            presetsSection
                        case .roundtables:
                            roundtablesSection
                        case .books:
                            bookshelfSection
                        case .study:
                            EmptyView()
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(DS.Surface.grouped)
            .onAppear { reconcileVisibleSection() }
            .onChange(of: visibleSections) { _, _ in reconcileVisibleSection() }
            .onChange(of: activeSection) { _, next in
                if next != .presets && effectiveEditMode.wrappedValue.isEditing {
                    effectiveEditMode.wrappedValue = .inactive
                }
            }
            .navigationTitle(UIDevice.current.userInterfaceIdiom == .phone ? activeSection.title : String(localized: "工作台"))
            .navigationBarTitleDisplayMode(UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic)
            .toolbar {
                PadCompactSpaceToolbarContent()
                if UIDevice.current.userInterfaceIdiom == .pad {
                    ToolbarItem(placement: .topBarTrailing) {
                        OptionalModuleControls(compact: true)
                    }
                }
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成", action: onClose)
                            .tint(.primary)
                    }
                }
                if activeSection == .presets {
                    ToolbarItem(placement: .topBarTrailing) {
                        EditButton()
                            .accessibilityIdentifier("assistants.editPresets")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let onOpenSpace {
                        Menu {
                            Button { showCreateSheet = true } label: { Label("新建助手", systemImage: "plus") }
                            Button { startingLibraryDiscussion = true } label: { Label("用一组资料新建对话", systemImage: "books.vertical") }
                                .disabled(books.isEmpty)
                            if preferences.showsGroupChat {
                                Button { showGroupSetup = true } label: { Label("发起圆桌群聊", systemImage: "person.3") }
                            }
                            Divider()
                            Button { onOpenSpace(.bookshelf) } label: { Label("书架", systemImage: "books.vertical") }
                            if preferences.showsBookFriends {
                                Button { onOpenSpace(.friends) } label: { Label("好友", systemImage: "person.2") }
                            }
                        } label: { Label("工作台操作", systemImage: "ellipsis.circle") }
                        .accessibilityIdentifier("workshop.actions")
                    } else {
                        workshopCreationButton
                    }
                }
            }
            .environment(\.editMode, effectiveEditMode)
            .bookshelfSharedModals(
                showingReadingNotes: $showingReadingNotes,
                startingLibraryDiscussion: $startingLibraryDiscussion,
                pickingBookFile: $pickingBookFile,
                bookToRemove: $bookToRemove,
                bookError: $bookError,
                providers: providers,
                preferences: preferences,
                modelContext: modelContext,
                onCreatedChat: { createdLibraryChatID = $0.id },
                onDismissCreatedChat: routeCreatedLibraryChatIfNeeded,
                onImportBookURL: importBookToShelf
            )
            .friendsSharedSheets(
                showBookFriends: $showBookFriends,
                preselectedBookID: preselectedBookID,
                invitedProfile: $invitedProfile,
                activeMemorySubject: $activeMemorySubject,
                invitingBookChat: $inviting,
                showGroupSetup: $showGroupSetup,
                providers: providers,
                presets: presets,
                onCreatedChat: { createdLibraryChatID = $0.id },
                onDismissCreatedChat: routeCreatedLibraryChatIfNeeded
            )
            .sheet(item: $editingPreset) { preset in
                AssistantEditorSheet(preset: preset)
            }
            .sheet(isPresented: $showCreateSheet) {
                AssistantEditorSheet(preset: nil)
            }
            .sheet(isPresented: $showEnglishCoach) {
                EnglishCoachHubView(onClose: { showEnglishCoach = false })
            }
        }
    }

    @ViewBuilder
    private var workshopCreationButton: some View {
        switch activeSection {
        case .friends:
            FriendsAddMenu(
                providers: providers,
                onCreateBookFriend: {
                    preselectedBookID = books.first?.id
                    showBookFriends = true
                },
                onCreateGroup: preferences.showsGroupChat ? { showGroupSetup = true } : nil
            )
        case .presets:
            Button { showCreateSheet = true } label: { Label("新建助手", systemImage: "plus") }
        case .books:
            Button { pickingBookFile = true } label: { Label("从文件导入书籍", systemImage: "plus") }
                .disabled(importingBook)
        case .roundtables:
            if preferences.showsGroupChat {
                Button { showGroupSetup = true } label: { Label("发起自定义圆桌", systemImage: "plus") }
            }
        case .study:
            EmptyView()
        }
    }

    private var sectionPicker: some View {
        Picker("分类", selection: $activeSection) {
            ForEach(visibleSections) { section in Text(section.title).tag(section) }
        }
    }

    @ViewBuilder
    private var adaptiveSectionPicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            sectionPicker.pickerStyle(.menu)
        } else {
            ViewThatFits(in: .horizontal) {
                sectionPicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                sectionPicker.pickerStyle(.menu)
            }
        }
    }

    private func emojiTile(_ emoji: String, fontSize: CGFloat, size: CGFloat) -> some View {
        AssistantEmojiIcon(emoji: emoji, font: .system(size: fontSize))
            .frame(width: size, height: size)
            .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }

    @ViewBuilder
    private func defaultAssistantButton(for preset: AssistantPreset, showsIcon: Bool) -> some View {
        let isDefault = preferences.defaultAssistantID == preset.id
        Button {
            preferences.defaultAssistantID = isDefault ? nil : preset.id
        } label: {
            if showsIcon {
                if isDefault {
                    Label("取消默认助手", systemImage: "star.slash")
                } else {
                    Label("设为默认助手", systemImage: "star")
                }
            } else {
                Text(isDefault ? String(localized: "取消默认助手") : String(localized: "设为默认助手"))
            }
        }
    }

    private func deleteCustomTemplateButton(_ template: GroupRoomTemplate) -> some View {
        Button(role: .destructive) {
            preferences.removeCustomGroupTemplate(id: template.id)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func newBookDiscussionButton(for book: BookVolume) -> some View {
        Button {
            startKnowledgeChat(with: book, newDiscussion: true)
        } label: {
            Label("新开讨论", systemImage: "square.and.pencil")
        }
    }

    // MARK: - iPad Editorial Card Stage

    private var padWorkshopStage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                HStack {
                    Spacer(minLength: 0)
                    adaptiveSectionPicker
                    Spacer(minLength: 0)
                }
                .padding(.top, DS.Spacing.xs)

                switch activeSection {
                case .presets:
                    padPresetsStage
                case .roundtables:
                    padRoundtablesStage
                default:
                    EmptyView()
                }
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.lg)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func emptyPresetsContent(prominentButton: Bool) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Label("暂无助手预设", systemImage: "sparkles")
                .font(.headline)
            Text("创建助手预设后，可以从这里开始对话。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if prominentButton {
                Button("新建助手") { showCreateSheet = true }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.solidFill)
                    .hoverEffect(.highlight)
            } else {
                Button("新建助手") { showCreateSheet = true }
            }
        }
        .accessibilityIdentifier("assistants.emptyPresets")
    }

    private func workshopPillButton(
        title: LocalizedStringKey,
        systemImage: String? = nil,
        verticalPadding: CGFloat = 7,
        useCapsuleHitShape: Bool = false,
        accessibilityLabel: Text,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, verticalPadding)
            .foregroundStyle(.primary)
            .background(theme.softFill, in: Capsule())
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .modifier(CapsuleOrRectContentShape(useCapsule: useCapsuleHitShape))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var padPresetsStage: some View {
        if presets.isEmpty {
            emptyPresetsContent(prominentButton: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.xl)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text("点击卡片可编辑提示词与采样参数，点击「对话」立即创建专属会话")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)

                LazyVGrid(columns: padGridColumns, spacing: DS.Spacing.lg) {
                    ForEach(presets) { preset in
                        padPresetCard(preset)
                    }
                }
            }
        }
    }

    private func padPresetCard(_ preset: AssistantPreset) -> some View {
        let isDefault = preferences.defaultAssistantID == preset.id
        let previewText: String = {
            if !preset.subtitle.isEmpty && !preset.systemPrompt.isEmpty {
                return "\(preset.subtitle) — \(preset.systemPrompt)"
            }
            return preset.subtitle.isEmpty ? preset.systemPrompt : preset.subtitle
        }()

        return VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Button {
                editingPreset = preset
            } label: {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    HStack(alignment: .top, spacing: DS.Spacing.md) {
                        emojiTile(preset.iconEmoji, fontSize: 28, size: 48)

                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            Text(preset.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if isDefault || preset.enableThinking {
                                HStack(spacing: DS.Spacing.xs) {
                                    if isDefault {
                                        DSBadge(text: "默认", icon: "star.fill", style: .accent(theme))
                                    }
                                    if preset.enableThinking {
                                        DSBadge(text: String(localized: "思考"), icon: "brain", style: .accent(theme))
                                    }
                                }
                            }
                        }

                        Spacer(minLength: 0)
                    }

                    Text(previewText)
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityHint(Text("编辑角色"))

            Divider().overlay(DS.Surface.hairline)

            HStack(spacing: DS.Spacing.sm) {
                if preset.useCustomTemperature {
                    Text(verbatim: "T \(preset.temperature.formatted(.number.precision(.fractionLength(1))))")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(DS.Surface.inkSecondary)
                }

                Spacer(minLength: 0)

                workshopPillButton(
                    title: "对话",
                    systemImage: "bubble.left.and.bubble.right.fill",
                    verticalPadding: 8,
                    useCapsuleHitShape: true,
                    accessibilityLabel: Text("与\(preset.name)对话")
                ) {
                    onStartChatWithPreset(preset)
                }
                .hoverEffect(.highlight)
            }
        }
        .dsCard(
            cornerRadius: DS.Radius.lg,
            fill: DS.Surface.card,
            borderColor: isDefault ? theme.tintColor.opacity(0.38) : DS.Surface.hairline,
            padding: DS.Spacing.lg
        )
        .contextMenu {
            Button {
                editingPreset = preset
            } label: {
                Label("编辑", systemImage: "slider.horizontal.3")
            }
            defaultAssistantButton(for: preset, showsIcon: true)
            Divider()
            Button(role: .destructive) {
                deletePreset(preset)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var padRoundtablesStage: some View {
        if !preferences.customGroupTemplates.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text("我的圆桌阵容")
                    .font(.headline)
                    .foregroundStyle(.primary)

                LazyVGrid(columns: padGridColumns, spacing: DS.Spacing.lg) {
                    ForEach(preferences.customGroupTemplates) { template in
                        padRoundtableCard(template)
                            .contextMenu {
                                deleteCustomTemplateButton(template)
                            }
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Text("精选圆桌阵容")
                .font(.headline)
                .foregroundStyle(.primary)

            LazyVGrid(columns: padGridColumns, spacing: DS.Spacing.lg) {
                ForEach(GroupRoomTemplate.builtInTemplates) { template in
                    padRoundtableCard(template)
                }
            }

            Text("在任意圆桌群聊的设置页点击「保存为我的圆桌模板」，即可在此一键复用自定义角色组合。")
                .font(.footnote)
                .foregroundStyle(DS.Surface.inkSecondary)
                .padding(.top, DS.Spacing.xxs)
        }
    }

    private func padRoundtableCard(_ template: GroupRoomTemplate) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(alignment: .top, spacing: DS.Spacing.md) {
                emojiTile(template.roomEmoji, fontSize: 28, size: 48)

                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(template.roomTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    DSBadge(text: String(localized: "\(template.seats.count) 人 · \(template.speakingMode.shortBadge)"), style: .neutral)
                }

                Spacer(minLength: 0)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Spacing.xs) {
                    ForEach(Array(template.seats.enumerated()), id: \.offset) { _, seat in
                        HStack(spacing: 5) {
                            AssistantEmojiIcon(emoji: seat.emoji, font: .system(size: 14))
                                .frame(width: 24, height: 24)
                                .background(Color(hex: seat.accentHex).opacity(0.18), in: Circle())
                            Text(verbatim: seat.title.isEmpty ? seat.name : seat.title)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.leading, 3)
                        .padding(.trailing, 8)
                        .padding(.vertical, 3)
                        .background(DS.Surface.subtle, in: Capsule())
                    }
                }
            }

            Text(template.subtitle)
                .font(.caption)
                .foregroundStyle(DS.Surface.inkSecondary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)

            Divider().overlay(DS.Surface.hairline)

            HStack(spacing: DS.Spacing.sm) {
                Text(template.speechStyle.displayName)
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)

                Spacer(minLength: 0)

                workshopPillButton(
                    title: "开聊",
                    systemImage: "person.3.fill",
                    verticalPadding: 8,
                    useCapsuleHitShape: true,
                    accessibilityLabel: Text("开始 \(template.roomTitle) 圆桌对话")
                ) {
                    startGroupChat(from: template)
                }
                .hoverEffect(.highlight)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func deletePreset(_ preset: AssistantPreset) {
        let deletedPresetID = preset.id
        do {
            try modelContext.save()
            try PresetKnowledgeStore.shared.setBindings(volumes: [], memories: nil, for: deletedPresetID) {
                try PendingSyncDeletions.delete(preset, kind: .preset, id: deletedPresetID, in: modelContext)
            }
            if !modelContext.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                try? PendingSyncDeletions.flush(in: modelContext.container, to: .shared)
            }
        } catch {
            modelContext.rollback()
            bookError = error.localizedDescription
        }
    }

    // MARK: - Section 1: Presets

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var presetsSection: some View {
        Section {
            if presets.isEmpty {
                emptyPresetsContent(prominentButton: false)
                    .padding(.vertical, DS.Spacing.sm)
            }
            ForEach(presets) { preset in
                HStack(spacing: DS.Spacing.md) {
                    Button {
                        editingPreset = preset
                    } label: {
                        HStack(spacing: DS.Spacing.md) {
                            emojiTile(preset.iconEmoji, fontSize: 26, size: 44)

                            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                HStack(spacing: DS.Spacing.xs) {
                                    Text(preset.name)
                                        .font(.body.weight(.semibold))
                                    if preferences.defaultAssistantID == preset.id {
                                        DSBadge(text: "默认", icon: "star.fill", style: .accent(theme))
                                    }
                                    if preset.enableThinking {
                                        DSBadge(text: String(localized: "思考"), style: .accent(theme))
                                    }
                                }
                                Text(preset.subtitle.isEmpty ? preset.systemPrompt : preset.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("编辑角色"))

                    workshopPillButton(
                        title: "对话",
                        accessibilityLabel: Text("与\(preset.name)对话")
                    ) {
                        onStartChatWithPreset(preset)
                    }
                }
                .padding(.vertical, 3)
                .contextMenu {
                    defaultAssistantButton(for: preset, showsIcon: false)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        deletePreset(preset)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }

                    Button {
                        editingPreset = preset
                    } label: {
                        Label("编辑", systemImage: "slider.horizontal.3")
                    }
                    .tint(.blue)
                }
            }
            .onMove(perform: movePresets)
        } header: {
            if !presets.isEmpty {
                Text("点击卡片可编辑提示词与采样参数，点击「对话」立即创建专属会话")
            }
        }
    }

    // MARK: - Section 2: Roundtable Templates

    @ViewBuilder
    private var roundtablesSection: some View {
        if !preferences.customGroupTemplates.isEmpty {
            Section("我的圆桌阵容") {
                ForEach(preferences.customGroupTemplates) { template in
                    roundtableRow(template)
                        .swipeActions(edge: .trailing) {
                            deleteCustomTemplateButton(template)
                        }
                }
            }
        }

        Section {
            ForEach(GroupRoomTemplate.builtInTemplates) { template in
                roundtableRow(template)
            }
        } header: {
            Text("精选圆桌阵容")
        } footer: {
            Text("在任意圆桌群聊的设置页点击「保存为我的圆桌模板」，即可在此一键复用自定义角色组合。")
        }
    }

    private func roundtableRow(_ template: GroupRoomTemplate) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: DS.Spacing.md))
        return layout {
            HStack(alignment: .top, spacing: DS.Spacing.md) {
                emojiTile(template.roomEmoji, fontSize: 26, size: 44)

                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    if large {
                        Text(template.roomTitle).font(.body.weight(.semibold))
                        Text("\(template.seats.count) 人 · \(template.speakingMode.shortBadge)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: DS.Spacing.xs) {
                            Text(template.roomTitle).font(.body.weight(.semibold))
                            DSBadge(text: String(localized: "\(template.seats.count) 人 · \(template.speakingMode.shortBadge)"), style: .neutral)
                        }
                    }
                    Text(template.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(large ? nil : 2)
                        .fixedSize(horizontal: false, vertical: large)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            workshopPillButton(
                title: "开聊",
                accessibilityLabel: Text("开始 \(template.roomTitle) 圆桌对话")
            ) {
                startGroupChat(from: template)
            }
        }
        .padding(.vertical, 3)
    }

    private func startGroupChat(from template: GroupRoomTemplate) {
        let ready = ProviderConfig.readyTargets(in: providers)
        guard !ready.isEmpty else {
            showGroupSetup = true
            return
        }
        let members = template.instantiate(using: ready, profiles: profiles.compactMap { try? $0.member() })
        let conv = Conversation(
            title: template.roomTitle,
            assistantEmoji: template.roomEmoji,
            systemPrompt: template.sharedTopicPrompt,
            isArenaMode: false,
            primaryTarget: members.first?.target
        )
        var s = AssistanceSettings()
        s.isGroupMode = true
        s.groupMembers = members
        s.groupSpeakingMode = template.speakingMode
        s.groupSpeechStyle = template.speechStyle
        conv.assistanceSettings = s
        modelContext.insert(conv)
        try? modelContext.save()
        openConversationInCurrentWindow(conv.id)
    }

    // MARK: - Section 3: Book Friends & Local Bookshelf

    @ViewBuilder
    private var bookFriendsSection: some View {
        BookFriendsDirectorySection(
            conversations: conversations,
            books: books,
            allowsGroupInvitations: preferences.showsGroupChat,
            onInviteBookFriend: { inviting = $0 },
            onOpenMemory: { activeMemorySubject = $0 }
        )
    }

    private var bookshelfSection: some View {
        Section {
            if books.isEmpty { LocalReadingSampleButton() }
            else {
                NavigationLink("书架语义检索") { SemanticShelfView() }
                    .accessibilityIdentifier("bookshelf.semanticSearch")
                Button { startingLibraryDiscussion = true } label: { Label("用一组资料新建对话", systemImage: "books.vertical") }
            }
            Button {
                pickingBookFile = true
            } label: {
                if importingBook {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取书中资料…")
                    }
                } else {
                    Label("从文件导入书籍", systemImage: "book.badge.plus")
                }
            }
            .disabled(importingBook)
            Button { showingReadingNotes = true } label: { Label("阅读笔记", systemImage: "book.and.pencil") }

            ForEach(ocrQueue.orderedJobs) { job in
                PDFOCRJobRow(job: job, queue: ocrQueue, theme: theme)
                    .padding(.vertical, 4)
            }

            let positions = BookshelfReadingMetrics.savedChapterMap(from: readingStates)
            ForEach(books) { book in
                shelfRow(book, savedChapter: positions[book.id])
                .padding(.vertical, 2)
                .contextMenu { newBookDiscussionButton(for: book) }
                .swipeActions(edge: .leading, allowsFullSwipe: false) { newBookDiscussionButton(for: book) }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        bookToRemove = book
                    } label: {
                        Label("从书架移除", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("我的书架（\(books.count)）")
        } footer: {
            Text("支持 EPUB、TXT、Markdown 和 PDF（含扫描版离线文字识别）。正文保存在本机，并随完整备份导出。")
        }
    }

    private func shelfRow(_ book: BookVolume, savedChapter: Int?) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: DS.Spacing.md) {
                DSIconTile(systemImage: "text.book.closed.fill", tint: theme.readableText, size: 38, cornerRadius: DS.Radius.sm)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: book.title).font(.headline).foregroundStyle(.primary)
                    if let chapter = savedChapter, !book.chapterTitles.isEmpty {
                        let index = min(max(0, chapter), book.chapterTitles.count - 1)
                        let title = book.chapterTitles[index]
                        Text("上次读到 \(title.isEmpty ? String(localized: "第 \(index + 1) 节") : title)")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("shelf.progress")
                    } else { Text("共 \(book.chapterTitles.count) 节").foregroundStyle(.secondary) }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                if large { shelfMenu(book) }
            }
            Button { startKnowledgeChat(with: book) } label: {
                Text(savedChapter == nil ? String(localized: "开始阅读") : String(localized: "继续阅读"))
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(maxWidth: large ? .infinity : nil)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(theme.softFill, in: Capsule())
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(savedChapter == nil ? Text("开始阅读《\(book.title)》") : Text("继续阅读《\(book.title)》"))
            if !large { shelfMenu(book) }
        }
    }

    private func shelfMenu(_ book: BookVolume) -> some View {
        Menu {
            newBookDiscussionButton(for: book)
            Button {
                preselectedBookID = book.id
                showBookFriends = true
            } label: { Label("创建角色", systemImage: "person.badge.plus") }
        } label: {
            Image(systemName: "ellipsis").frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
        }
        .accessibilityLabel(Text("《\(book.title)》的书籍操作"))
    }

    private func openConversationInCurrentWindow(_ id: UUID, openOriginal: Bool = false) {
        BookshelfReadingMetrics.openConversationInCurrentWindow(id, openOriginal: openOriginal, navigation: workspaceNavigation)
    }

    private func routeCreatedLibraryChatIfNeeded() {
        guard let id = createdLibraryChatID else { return }
        createdLibraryChatID = nil
        onClose?()
        openConversationInCurrentWindow(id)
    }

    private func startKnowledgeChat(with book: BookVolume, newDiscussion: Bool = false) {
        do {
            let chat = try BookshelfReadingMetrics.startKnowledgeChat(
                with: book,
                newDiscussion: newDiscussion,
                providers: providers,
                preferences: preferences,
                in: modelContext
            )
            onClose?()
            openConversationInCurrentWindow(chat.id, openOriginal: !newDiscussion)
        } catch { bookError = error.localizedDescription }
    }

    private func importBookToShelf(_ url: URL) {
        importingBook = true
        Task { @MainActor in
            defer { importingBook = false }
            do {
                preselectedBookID = try await BookImporter.importToShelf(url, in: modelContext).id
            } catch {
                bookError = error.localizedDescription
            }
        }
    }

    /// Persists the new order (also used by the preset strip in chat settings).
    private func movePresets(from source: IndexSet, to destination: Int) {
        var reordered = presets
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, preset) in reordered.enumerated() where preset.sortOrder != index {
            preset.sortOrder = index
        }
        try? modelContext.save()
    }
}

private struct CapsuleOrRectContentShape: ViewModifier {
    let useCapsule: Bool

    func body(content: Content) -> some View {
        if useCapsule {
            content.contentShape(Capsule())
        } else {
            content.contentShape(Rectangle())
        }
    }
}
