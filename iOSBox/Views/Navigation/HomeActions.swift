import SwiftUI
import FugueExtensionShared

enum HomeActions {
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

struct HomeOptions: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("home.actions") private var order = HomeActions.initial
    @AppStorage("home.showShortcuts") private var shortcuts = false
    @AppStorage("home.hideLearning") private var hideLearning = false
    @AppStorage("home.launch") private var launch = PhoneWorkspaceTab.conversation
    var body: some View {
        let actions = HomeActions.ordered(order)
        NavigationStack {
            List {
                Picker("启动页面", selection: $launch) {
                    ForEach(PhoneWorkspaceTab.allCases, id: \.rawValue) { tab in Text(tab.title).tag(tab) }
                }
                Toggle("显示快捷动作", isOn: $shortcuts)
                Toggle("隐藏学习入口", isOn: $hideLearning)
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
    @AppStorage("home.actions") private var order = HomeActions.initial
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(HomeActions.ordered(order)) { action in
                    Button { QuickEntryInbox.shared.enqueue(action) } label: {
                        Label { Text(verbatim: action.shortTitle) } icon: { Image(systemName: action.systemImage) }
                            .padding(.horizontal, 10).frame(minHeight: DS.TouchTarget.minimum)
                            .background(DS.Surface.card, in: Capsule())
                    }
                }
            }
        }
    }
}
