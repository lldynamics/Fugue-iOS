import SwiftData
import SwiftUI

enum WorkshopStageLayout {
    static let padGridColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 290, maximum: 420), spacing: DS.Spacing.lg, alignment: .top)
    ]
}

struct WorkshopEmojiTile: View {
    let emoji: String
    let fontSize: CGFloat
    let size: CGFloat
    let theme: DS.AccentTheme

    var body: some View {
        AssistantEmojiIcon(emoji: emoji, font: .system(size: fontSize))
            .frame(width: size, height: size)
            .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }
}

struct WorkshopPillButton: View {
    let title: LocalizedStringKey
    var systemImage: String? = nil
    var verticalPadding: CGFloat = 7
    var useCapsuleHitShape: Bool = false
    let theme: DS.AccentTheme
    let accessibilityLabel: Text
    let action: () -> Void

    var body: some View {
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

enum WorkshopPresetActions {
    @MainActor
    static func delete(_ preset: AssistantPreset, in modelContext: ModelContext) -> String? {
        let deletedPresetID = preset.id
        do {
            try modelContext.save()
            try PresetKnowledgeStore.shared.setBindings(volumes: [], memories: nil, for: deletedPresetID) {
                try PendingSyncDeletions.delete(preset, kind: .preset, id: deletedPresetID, in: modelContext)
            }
            if !modelContext.container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                try? PendingSyncDeletions.flush(in: modelContext.container, to: .shared)
            }
            return nil
        } catch {
            modelContext.rollback()
            return error.localizedDescription
        }
    }

    @MainActor
    static func move(_ presets: [AssistantPreset], from source: IndexSet, to destination: Int, in modelContext: ModelContext) {
        var reordered = presets
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, preset) in reordered.enumerated() where preset.sortOrder != index {
            preset.sortOrder = index
        }
        try? modelContext.save()
    }
}

private struct WorkshopEmptyPresetsContent: View {
    let prominentButton: Bool
    let theme: DS.AccentTheme
    let onCreate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Label("暂无助手预设", systemImage: "sparkles")
                .font(.headline)
            Text("创建助手预设后，可以从这里开始对话。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if prominentButton {
                Button("新建助手", action: onCreate)
                    .buttonStyle(.borderedProminent)
                    .tint(theme.solidFill)
                    .hoverEffect(.highlight)
            } else {
                Button("新建助手", action: onCreate)
            }
        }
        .accessibilityIdentifier("assistants.emptyPresets")
    }
}

private struct DefaultAssistantToggleButton: View {
    let preset: AssistantPreset
    let preferences: AppPreferences
    let showsIcon: Bool

    var body: some View {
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
}

struct WorkshopPresetsPadStage: View {
    let presets: [AssistantPreset]
    let preferences: AppPreferences
    let onCreatePreset: () -> Void
    let onEditPreset: (AssistantPreset) -> Void
    let onStartChatWithPreset: (AssistantPreset) -> Void
    let onError: (String) -> Void

    @Environment(\.modelContext) private var modelContext

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        if presets.isEmpty {
            WorkshopEmptyPresetsContent(prominentButton: true, theme: theme, onCreate: onCreatePreset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.xl)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text("点击卡片可编辑提示词与采样参数，点击「对话」立即创建专属会话")
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)

                LazyVGrid(columns: WorkshopStageLayout.padGridColumns, spacing: DS.Spacing.lg) {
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
                onEditPreset(preset)
            } label: {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    HStack(alignment: .top, spacing: DS.Spacing.md) {
                        WorkshopEmojiTile(emoji: preset.iconEmoji, fontSize: 28, size: 48, theme: theme)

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

                WorkshopPillButton(
                    title: "对话",
                    systemImage: "bubble.left.and.bubble.right.fill",
                    verticalPadding: 8,
                    useCapsuleHitShape: true,
                    theme: theme,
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
                onEditPreset(preset)
            } label: {
                Label("编辑", systemImage: "slider.horizontal.3")
            }
            DefaultAssistantToggleButton(preset: preset, preferences: preferences, showsIcon: true)
            Divider()
            Button(role: .destructive) {
                if let error = WorkshopPresetActions.delete(preset, in: modelContext) {
                    onError(error)
                }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}

struct WorkshopPresetsListSection: View {
    let presets: [AssistantPreset]
    let preferences: AppPreferences
    let onCreatePreset: () -> Void
    let onEditPreset: (AssistantPreset) -> Void
    let onStartChatWithPreset: (AssistantPreset) -> Void
    let onError: (String) -> Void

    @Environment(\.modelContext) private var modelContext

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        Section {
            if presets.isEmpty {
                WorkshopEmptyPresetsContent(prominentButton: false, theme: theme, onCreate: onCreatePreset)
                    .padding(.vertical, DS.Spacing.sm)
            }
            ForEach(presets) { preset in
                HStack(spacing: DS.Spacing.md) {
                    Button {
                        onEditPreset(preset)
                    } label: {
                        HStack(spacing: DS.Spacing.md) {
                            WorkshopEmojiTile(emoji: preset.iconEmoji, fontSize: 26, size: 44, theme: theme)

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

                    WorkshopPillButton(
                        title: "对话",
                        theme: theme,
                        accessibilityLabel: Text("与\(preset.name)对话")
                    ) {
                        onStartChatWithPreset(preset)
                    }
                }
                .padding(.vertical, 3)
                .contextMenu {
                    DefaultAssistantToggleButton(preset: preset, preferences: preferences, showsIcon: false)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        if let error = WorkshopPresetActions.delete(preset, in: modelContext) {
                            onError(error)
                        }
                    } label: {
                        Label("删除", systemImage: "trash")
                    }

                    Button {
                        onEditPreset(preset)
                    } label: {
                        Label("编辑", systemImage: "slider.horizontal.3")
                    }
                    .tint(.blue)
                }
            }
            .onMove { source, destination in
                WorkshopPresetActions.move(presets, from: source, to: destination, in: modelContext)
            }
        } header: {
            if !presets.isEmpty {
                Text("点击卡片可编辑提示词与采样参数，点击「对话」立即创建专属会话")
            }
        }
    }
}
