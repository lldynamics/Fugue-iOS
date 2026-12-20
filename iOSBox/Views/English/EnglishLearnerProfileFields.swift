import SwiftUI
import FugueCore
import FuguePersistence

struct EnglishLearnerProfileFields: View {
    let draft: Binding<EnglishLearnerProfile>
    let preferences: AppPreferences
    let profileOptionsLayout: AnyLayout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    private var theme: DS.AccentTheme { preferences.accentTheme }

    @ViewBuilder
    private func profileChoiceLabel(_ text: Text, selected: Bool) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            if selected && differentiateWithoutColor {
                Image(systemName: "checkmark").accessibilityHidden(true)
            }
            text
        }
    }

    private func selectableOptionButton<Label: View>(
        selected: Bool,
        solidFill: Bool = false,
        alignment: Alignment = .center,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let fill: Color = selected ? (solidFill ? theme.solidFill : theme.softFill) : DS.Surface.card
        let border: Color = selected ? (solidFill ? .clear : theme.tintColor.opacity(0.35)) : DS.Surface.hairline
        return Button {
            preferences.triggerSelectionHaptic()
            action()
        } label: {
            label()
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: alignment)
                .background(fill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous).strokeBorder(border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Text("1. 当前英语开口阶段")
                .font(.subheadline.weight(.bold))

            ForEach(EnglishProficiencyLevel.allCases) { level in
                let selected = draft.wrappedValue.level == level
                selectableOptionButton(selected: selected, alignment: .leading) {
                    draft.wrappedValue.level = level
                } label: {
                    HStack(alignment: .top, spacing: DS.Spacing.sm) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? theme.readableText : DS.Surface.inkSecondary)
                            .accessibilityHidden(true)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(level.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(level.subtitle)
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(DS.Spacing.md)
                }
            }
        }

        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text("2. 核心学习场景")
                .font(.subheadline.weight(.bold))

            ForEach(EnglishLearningGoal.allCases) { goal in
                let selected = draft.wrappedValue.goal == goal
                selectableOptionButton(selected: selected) {
                    draft.wrappedValue.goal = goal
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: goal.icon)
                            .font(.subheadline)
                            .foregroundStyle(selected ? theme.readableText : DS.Surface.inkSecondary)
                            .frame(minWidth: 24)
                            .accessibilityHidden(true)
                        Text(goal.title)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(theme.readableText)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, DS.Spacing.md)
                }
            }
        }

        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text("3. 标准口音与每日预算")
                .font(.subheadline.weight(.bold))

            profileOptionsLayout {
                ForEach(EnglishAccentPreference.allCases) { accent in
                    let selected = draft.wrappedValue.accent == accent
                    selectableOptionButton(selected: selected, solidFill: true) {
                        draft.wrappedValue.accent = accent
                    } label: {
                        profileChoiceLabel(Text(accent.title), selected: selected)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(selected ? theme.solidForeground : .primary)
                    }
                }
            }

            profileOptionsLayout {
                ForEach([10, 15, 25], id: \.self) { mins in
                    let selected = draft.wrappedValue.dailyMinutes == mins
                    selectableOptionButton(selected: selected) {
                        draft.wrappedValue.dailyMinutes = mins
                    } label: {
                        profileChoiceLabel(Text("\(mins) 分钟 / 天"), selected: selected)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(selected ? theme.readableText : .primary)
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Text("4. 个人职业或兴趣标签（选填，让话题更贴身）")
                .font(.subheadline.weight(.bold))

            TextField(
                "例如：iOS 独立开发、远程团队协作、科幻电影、精品咖啡…",
                text: draft.customInterest,
                axis: .vertical
            )
            .lineLimit(2...4)
            .padding(DS.Spacing.md)
            .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
        }
    }

}
