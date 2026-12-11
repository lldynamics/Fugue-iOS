import SwiftData
import SwiftUI

enum WorkshopRoundtableActions {
    @MainActor
    static func startGroupChat(
        from template: GroupRoomTemplate,
        providers: [ProviderConfig],
        profiles: [PersonaProfile],
        in modelContext: ModelContext,
        onNeedSetup: () -> Void,
        onOpenConversation: (Conversation) -> Void
    ) {
        guard AppPreferences.shared.showsGroupChat else { return }
        let ready = ProviderConfig.readyTargets(in: providers)
        guard !ready.isEmpty else {
            onNeedSetup()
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
        var settings = AssistanceSettings()
        settings.isGroupMode = true
        settings.groupMembers = members
        settings.groupSpeakingMode = template.speakingMode
        settings.groupSpeechStyle = template.speechStyle
        conv.assistanceSettings = settings
        modelContext.insert(conv)
        try? modelContext.save()
        onOpenConversation(conv)
    }

    static func deleteCustomTemplateButton(_ template: GroupRoomTemplate, preferences: AppPreferences) -> some View {
        Button(role: .destructive) {
            preferences.removeCustomGroupTemplate(id: template.id)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }
}

struct WorkshopRoundtablesPadStage: View {
    let providers: [ProviderConfig]
    let profiles: [PersonaProfile]
    let preferences: AppPreferences
    let onNeedGroupSetup: () -> Void
    let onOpenConversation: (Conversation) -> Void

    @Environment(\.modelContext) private var modelContext

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        if !preferences.customGroupTemplates.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text("我的圆桌阵容")
                    .font(.headline)
                    .foregroundStyle(.primary)

                LazyVGrid(columns: WorkshopStageLayout.padGridColumns, spacing: DS.Spacing.lg) {
                    ForEach(preferences.customGroupTemplates) { template in
                        padRoundtableCard(template)
                            .contextMenu {
                                WorkshopRoundtableActions.deleteCustomTemplateButton(template, preferences: preferences)
                            }
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Text("精选圆桌阵容")
                .font(.headline)
                .foregroundStyle(.primary)

            LazyVGrid(columns: WorkshopStageLayout.padGridColumns, spacing: DS.Spacing.lg) {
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
                WorkshopEmojiTile(emoji: template.roomEmoji, fontSize: 28, size: 48, theme: theme)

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

                WorkshopPillButton(
                    title: "开聊",
                    systemImage: "person.3.fill",
                    verticalPadding: 8,
                    useCapsuleHitShape: true,
                    theme: theme,
                    accessibilityLabel: Text("开始 \(template.roomTitle) 圆桌对话")
                ) {
                    WorkshopRoundtableActions.startGroupChat(
                        from: template,
                        providers: providers,
                        profiles: profiles,
                        in: modelContext,
                        onNeedSetup: onNeedGroupSetup,
                        onOpenConversation: onOpenConversation
                    )
                }
                .hoverEffect(.highlight)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }
}

struct WorkshopRoundtablesListSection: View {
    let providers: [ProviderConfig]
    let profiles: [PersonaProfile]
    let preferences: AppPreferences
    let onNeedGroupSetup: () -> Void
    let onOpenConversation: (Conversation) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        if !preferences.customGroupTemplates.isEmpty {
            Section("我的圆桌阵容") {
                ForEach(preferences.customGroupTemplates) { template in
                    roundtableRow(template)
                        .swipeActions(edge: .trailing) {
                            WorkshopRoundtableActions.deleteCustomTemplateButton(template, preferences: preferences)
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
                WorkshopEmojiTile(emoji: template.roomEmoji, fontSize: 26, size: 44, theme: theme)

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

            WorkshopPillButton(
                title: "开聊",
                theme: theme,
                accessibilityLabel: Text("开始 \(template.roomTitle) 圆桌对话")
            ) {
                WorkshopRoundtableActions.startGroupChat(
                    from: template,
                    providers: providers,
                    profiles: profiles,
                    in: modelContext,
                    onNeedSetup: onNeedGroupSetup,
                    onOpenConversation: onOpenConversation
                )
            }
        }
        .padding(.vertical, 3)
    }
}
