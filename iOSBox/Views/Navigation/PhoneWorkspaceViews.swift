import SwiftData
import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var usesPhoneWorkspace = false
    @Entry var phoneWorkspaceWidth: CGFloat = 0
    @Entry var phoneHistoryVisible: Binding<Bool>? = nil
    @Entry var prefersTwoPagePDF = false
}

struct ChatSidePanelPreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

enum PhoneWorkspaceTab: String, CaseIterable {
    case conversation, friends, library

    var title: LocalizedStringKey {
        switch self {
        case .conversation: "对话"
        case .friends: "好友"
        case .library: "资料库"
        }
    }

    var symbol: String {
        switch self {
        case .conversation: "bubble.left"
        case .friends: "person.2"
        case .library: "book"
        }
    }

    static func visibleTabs(showsFriends: Bool) -> [PhoneWorkspaceTab] {
        showsFriends ? [.conversation, .friends, .library] : [.conversation, .library]
    }
}

struct PhoneWorkspaceTabBar: View {
    let selection: PhoneWorkspaceTab
    let accent: DS.AccentTheme
    var showsFriends = true
    let onSelect: (PhoneWorkspaceTab) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(PhoneWorkspaceTab.visibleTabs(showsFriends: showsFriends), id: \.self) { tab in
                Button { onSelect(tab) } label: {
                    VStack(spacing: DS.Spacing.xxs) {
                        Image(systemName: tab.symbol).font(.body.weight(.medium))
                        Text(tab.title).font(.caption.weight(.medium))
                    }
                    .foregroundStyle(selection == tab ? accent.readableText : .secondary)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(tab.title))
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
                .accessibilityIdentifier("workspace.tab.\(tab.rawValue)")
            }
        }
        .padding(.vertical, DS.Spacing.xxs)
        .background(DS.Surface.canvas.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.bottomDock")
    }
}

struct PhoneWorkspaceRow: View {
    let title: String
    var subtitle: String? = nil
    let symbol: String

    var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(.tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(verbatim: title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                if let subtitle {
                    Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, DS.Spacing.xs)
        .frame(minHeight: DS.TouchTarget.minimum)
        .contentShape(Rectangle())
    }
}

struct OptionalModuleControls: View {
    var compact: Bool = false
    @State private var preferences = AppPreferences.shared
    @State private var showingModules = false

    var body: some View {
        Button { showingModules = true } label: {
            if compact {
                Text("管理模块")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(preferences.accentTheme.readableText)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum, alignment: .trailing)
                    .contentShape(Rectangle())
            } else {
                Label("管理可选功能", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.optionalModules")
        .sheet(isPresented: $showingModules) {
            NavigationStack {
                Form {
                    Toggle("AI 英语私教", isOn: $preferences.moduleEnglishCoachEnabled)
                        .accessibilityIdentifier("optionalModules.english")
                    Toggle("圆桌群聊", isOn: $preferences.moduleGroupChatEnabled)
                        .disabled(preferences.simpleDailyMode)
                        .accessibilityIdentifier("optionalModules.roundtables")
                    if !preferences.showsEnglishCoach && (CoachRuntime.shared.loadFailure != nil || !CoachRuntime.shared.journalEntries.isEmpty || !CoachRuntime.shared.freePracticeSessions.isEmpty) {
                        NavigationLink("学习日志") { EnglishCoachHubView(journalOnly: true) }
                    }
                }
                .navigationTitle("管理可选功能")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingModules = false }
                            .accessibilityIdentifier("optionalModules.done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
