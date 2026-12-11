import SwiftUI

struct SlashCommandPopover: View {
    let query: String
    let onSelectCommand: (SlashPromptCommand) -> Void

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }

    private var highlightsFirstMatch: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func matches(for query: String) -> [SlashPromptCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bare = q.hasPrefix("/") ? String(q.dropFirst()) : q
        guard !bare.isEmpty else { return SlashPromptCommand.builtIns }
        return SlashPromptCommand.builtIns.filter {
            $0.command.lowercased().contains(q) ||
                $0.title.lowercased().contains(bare) ||
                $0.subtitle.lowercased().contains(bare)
        }
    }

    var body: some View {
        let filteredCommands = Self.matches(for: query)
        if !filteredCommands.isEmpty {
            let firstCommandID = highlightsFirstMatch ? filteredCommands.first?.id : nil

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredCommands) { cmd in
                        let isHighlighted = cmd.id == firstCommandID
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
                                    }
                                    Text(cmd.subtitle)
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
                    }

                }
                .padding(4)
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
