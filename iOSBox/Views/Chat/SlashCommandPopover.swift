import SwiftUI

enum ComposerPopoverNavigation {
    static func clamped(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, index), count - 1)
    }

    static func step(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let base = clamped(current, count: count)
        return (base + delta % count + count) % count
    }
}

struct SlashCommandPopover: View {
    let query: String
    var selectedIndex: Int = 0
    var onManageCustomCommands: (() -> Void)? = nil
    let onSelectCommand: (SlashPromptCommand) -> Void

    @State private var customStore = CustomSlashCommandStore.shared
    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private var highlightsFirstMatch: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor
    static func matches(for query: String, store: CustomSlashCommandStore = .shared) -> [SlashPromptCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bare = q.hasPrefix("/") ? String(q.dropFirst()) : q
        let pool = store.allCommands
        guard !bare.isEmpty else { return pool }
        return pool.filter {
            $0.command.lowercased().contains(q) ||
                $0.title.lowercased().contains(bare) ||
                $0.subtitle.lowercased().contains(bare)
        }
    }

    var body: some View {
        let filteredCommands = Self.matches(for: query, store: customStore)
        if !filteredCommands.isEmpty {
            let activeIndex = ComposerPopoverNavigation.clamped(selectedIndex, count: filteredCommands.count)
            let activeCommandID = highlightsFirstMatch ? filteredCommands[activeIndex].id : nil

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredCommands) { cmd in
                            let isHighlighted = cmd.id == activeCommandID
                            Button {
                                onSelectCommand(cmd)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: cmd.symbol)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 6) {
                                            Text(cmd.command)
                                                .font(.caption.monospaced().weight(.semibold))
                                                .foregroundStyle(Color.accentColor)
                                            Text(cmd.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            if cmd.isCustom {
                                                DSBadge(text: "自定义", style: .accent(theme))
                                            }
                                        }
                                        Text(cmd.subtitle.isEmpty ? cmd.templatePrefix : cmd.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    isHighlighted ? theme.softFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .id(cmd.id)
                        }
                        if let onManageCustomCommands {
                            Divider().padding(.vertical, 2)
                            Button(action: onManageCustomCommands) {
                                HStack(spacing: 8) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(theme.readableText)
                                        .frame(width: 22)
                                    Text("管理自定义斜杠指令…")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(theme.readableText)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .accessibilityIdentifier("slashPopover.manage")
                        }
                    }
                    .padding(4)
                }
                .onChange(of: activeCommandID) { _, id in
                    guard let id else { return }
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.14)) {
                        proxy.scrollTo(id)
                    }
                }
            }
            .frame(maxHeight: 220)
            .frame(maxWidth: 520, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
        }
    }
}
