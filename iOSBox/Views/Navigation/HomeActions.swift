import SwiftUI
import FugueExtensionShared

enum HomeFocus: String, CaseIterable {
    case conversations, reading, work

    var title: LocalizedStringKey {
        switch self {
        case .conversations: "对话优先"
        case .reading: "阅读优先"
        case .work: "工作优先"
        }
    }
}

enum HomeActions {
    static let homeDefault = "new-chat,voice-note,scan-document"
    static let initial = "new-chat,voice-note,scan-document,bookmarks"
    static func ordered(_ value: String) -> [QuickEntryAction] {
        var seen = Set<QuickEntryAction>()
        return value.split(separator: ",").compactMap { QuickEntryAction(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }
    }

    @MainActor static func install(in application: UIApplication) {
        let value = UserDefaults.standard.string(forKey: "home.actions") ?? initial
        application.shortcutItems = ordered(value).prefix(4).map { QuickActionAppDelegate.shortcut($0) }
    }
}

enum WorkspaceExperiencePreset: String, CaseIterable, Identifiable, Sendable {
    case lightChat
    case deepReading
    case fullWorkbench

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .lightChat: "轻聊日常"
        case .deepReading: "深度伴读"
        case .fullWorkbench: "全功能工作台"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .lightChat: "聚焦对话本身，收起进阶工具与统计入口"
        case .deepReading: "优先展示阅读进度、学习入口与书中好友"
        case .fullWorkbench: "工作优先，展开项目、工具、好友与用量看板"
        }
    }

    var symbol: String {
        switch self {
        case .lightChat: "bubble.left.and.text.bubble.right"
        case .deepReading: "books.vertical"
        case .fullWorkbench: "square.grid.2x2"
        }
    }

    @MainActor
    func apply(to preferences: AppPreferences = .shared, defaults: UserDefaults = .standard) {
        switch self {
        case .lightChat:
            defaults.set(HomeFocus.conversations.rawValue, forKey: "home.focus")
            defaults.set(true, forKey: "home.hideLearning")
            defaults.set(true, forKey: "home.showShortcuts")
            defaults.set(false, forKey: "home.showFiles")
            preferences.simpleDailyMode = true
            preferences.moduleUsageTabEnabled = false
        case .deepReading:
            defaults.set(HomeFocus.reading.rawValue, forKey: "home.focus")
            defaults.set(false, forKey: "home.hideLearning")
            defaults.set(true, forKey: "home.showShortcuts")
            defaults.set(true, forKey: "home.showFiles")
            preferences.simpleDailyMode = false
            preferences.moduleBookFriendsEnabled = true
        case .fullWorkbench:
            defaults.set(HomeFocus.work.rawValue, forKey: "home.focus")
            defaults.set(false, forKey: "home.hideLearning")
            defaults.set(true, forKey: "home.showShortcuts")
            defaults.set(true, forKey: "home.showFiles")
            preferences.simpleDailyMode = false
            preferences.moduleBookFriendsEnabled = true
            preferences.moduleUsageTabEnabled = true
        }
    }

    @MainActor
    static func matching(preferences: AppPreferences = .shared, defaults: UserDefaults = .standard) -> Self? {
        let focus = defaults.string(forKey: "home.focus").flatMap(HomeFocus.init(rawValue:)) ?? .conversations
        let hideLearning = defaults.bool(forKey: "home.hideLearning")
        let showFiles = defaults.object(forKey: "home.showFiles") == nil ? true : defaults.bool(forKey: "home.showFiles")

        guard defaults.object(forKey: "home.showShortcuts") as? Bool ?? true else { return nil }
        if preferences.simpleDailyMode && focus == .conversations && hideLearning && !showFiles && !preferences.moduleUsageTabEnabled {
            return .lightChat
        }
        guard showFiles else { return nil }
        if !preferences.simpleDailyMode && focus == .reading && !hideLearning && preferences.moduleBookFriendsEnabled {
            return .deepReading
        }
        if !preferences.simpleDailyMode && focus == .work && !hideLearning
            && preferences.moduleBookFriendsEnabled && preferences.moduleUsageTabEnabled {
            return .fullWorkbench
        }
        return nil
    }
}

struct WorkspacePresetPickerSection: View {
    @State private var preferences = AppPreferences.shared
    @AppStorage("home.focus") private var focusRaw = HomeFocus.conversations.rawValue
    @AppStorage("home.hideLearning") private var hideLearning = false
    @AppStorage("home.showFiles") private var showFiles = true
    @AppStorage("home.showShortcuts") private var showShortcuts = true

    private var activePreset: WorkspaceExperiencePreset? {
        // Touch AppStorage properties so SwiftUI re-evaluates when home toggles change.
        _ = (focusRaw, hideLearning, showFiles, showShortcuts)
        return WorkspaceExperiencePreset.matching(preferences: preferences)
    }

    var body: some View {
        let current = activePreset
        Section {
            ForEach(WorkspaceExperiencePreset.allCases) { preset in
                let selected = current == preset
                Button {
                    preset.apply(to: preferences)
                    preferences.triggerSelectionHaptic()
                } label: {
                    HStack(spacing: DS.Spacing.md) {
                        DSIconTile(
                            systemImage: preset.symbol,
                            tint: selected ? preferences.accentTheme.readableText : DS.Surface.inkSecondary,
                            size: 34,
                            cornerRadius: DS.Radius.sm
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: DS.Spacing.xs)
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(preferences.accentTheme.readableText)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("workspace.preset.\(preset.rawValue)")
            }
        } header: {
            Text("一键场景预设")
        } footer: {
            Text("按使用场景快速联动首页焦点、界面简化与模块开关，不删除任何已有数据，下方各项仍可单独微调。")
        }
    }
}

struct HomeOptions: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("home.actions") private var order = HomeActions.homeDefault
    @AppStorage("home.showShortcuts") private var shortcuts = true
    @AppStorage("home.focus") private var focus = HomeFocus.conversations
    @AppStorage("home.showFiles") private var showFiles = true
    @AppStorage("home.hideLearning") private var hideLearning = false
    @AppStorage("home.launch") private var launch = PhoneWorkspaceTab.conversation
    var body: some View {
        let actions = HomeActions.ordered(order)
        NavigationStack {
            List {
                WorkspacePresetPickerSection()
                Section("首页布局") {
                    Picker("启动页面", selection: $launch) {
                        ForEach(PhoneWorkspaceTab.visibleTabs(showsFriends: AppPreferences.shared.showsFriendsWorkspace), id: \.rawValue) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    Picker("首页优先展示", selection: $focus) {
                        ForEach(HomeFocus.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }.accessibilityIdentifier("home.focus")
                    Toggle("显示快捷动作", isOn: $shortcuts)
                    if shortcuts { Toggle("显示文件导入", isOn: $showFiles) }
                    Toggle("隐藏学习入口", isOn: $hideLearning)
                }
                Section {
                    ForEach(actions) { action in
                        Label { Text(verbatim: action.title) } icon: { Image(systemName: action.systemImage) }
                    }
                    .onMove { indices, to in
                        var next = actions
                        next.move(fromOffsets: indices, toOffset: to)
                        order = next.map(\.rawValue).joined(separator: ",")
                    }
                    .onDelete { indices in
                        var next = actions
                        next.remove(atOffsets: indices)
                        order = next.map(\.rawValue).joined(separator: ",")
                    }
                    ForEach(QuickEntryAction.allCases.filter { !actions.contains($0) }) { action in
                        Button { order = (actions + [action]).map(\.rawValue).joined(separator: ",") }
                            label: { Label { Text(verbatim: action.title) } icon: { Image(systemName: "plus.circle") } }
                    }
                } footer: { Text("前四项也会出现在长按应用图标的菜单中。") }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("自定义首页")
            .toolbar { Button("完成") { dismiss() } }
            .onChange(of: order) { HomeActions.install(in: UIApplication.shared) }
        }
    }
}

struct HomeShortcutRow: View {
    let compose: (PhoneComposeEntry) -> Void
    @AppStorage("home.actions") private var order = HomeActions.homeDefault
    @AppStorage("home.showFiles") private var showFiles = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let actions = HomeActions.ordered(order)
        let columns = typeSize.isAccessibilitySize ? 2 : min(4, max(1, actions.count + (showFiles ? 1 : 0)))
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.xs), count: columns), spacing: DS.Spacing.xs) {
            if showFiles && !actions.contains(.newChat) { fileButton }
            ForEach(actions) { action in
                Button {
                    if action == .newChat { compose(.writing) }
                    else { QuickEntryInbox.shared.enqueue(action) }
                } label: {
                    shortcut(action == .newChat ? String(localized: "提问") : action.shortTitle, symbol: action.systemImage)
                }.accessibilityIdentifier("home.action.\(action.id)")
                if showFiles && action == .newChat { fileButton }
            }
        }
    }

    private var fileButton: some View {
        Button { compose(.files) } label: {
            shortcut(String(localized: "导入文件"), symbol: "doc.badge.plus")
        }.accessibilityIdentifier("home.action.files")
    }

    private func shortcut(_ title: String, symbol: String) -> some View {
        VStack(spacing: DS.Spacing.xs) {
            Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(AppPreferences.shared.accentTheme.readableText)
            Text(verbatim: title).font(.caption.weight(.medium)).multilineTextAlignment(.center)
        }
        .padding(.vertical, DS.Spacing.sm)
        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
        .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        .contentShape(Rectangle())
    }
}
