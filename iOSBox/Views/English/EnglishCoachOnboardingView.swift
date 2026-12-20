import SwiftUI
import FugueCore
import FuguePersistence

struct EnglishCoachOnboardingView: View {
    @Binding var onboardingDraft: EnglishLearnerProfile
    let preferences: AppPreferences
    let store: CoachRuntime
    let profileOptionsLayout: AnyLayout
    let hasModel: Bool
    let startLesson: () -> Void
    let startSample: () -> Void
    let startPractice: () -> Void

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    HStack(spacing: 10) {
                        FugueSealMark(character: "初", size: 30, theme: theme)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("定制你的无课本 AI 语习私教")
                                .font(.system(.title3, design: .serif).weight(.bold))
                                .foregroundStyle(.primary)
                            Text("英语微课排课 · 逐词跟读 · 8 语种双模实战 · 跨账号复习池")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }

                    Text("告别死背固定教材。模型外教会根据你的水平、职业兴趣与每次开口暴露的薄弱点，动态生成专属微课、双模语音实战与科学间隔复习。")
                        .font(DS.Typography.prose(.subheadline, serif: preferences.literarySerifBody))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineSpacing(4)
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)

                EnglishLearnerProfileFields(draft: $onboardingDraft, preferences: preferences, profileOptionsLayout: profileOptionsLayout)

                VStack(spacing: DS.Spacing.sm) {
                    Button {
                        preferences.triggerSelectionHaptic()
                        store.completeOnboarding(with: onboardingDraft)
                        startLesson()
                    } label: {
                        Label(
                            hasModel
                                ? String(localized: "开启私教 · 生成今日第 1 课")
                                : String(localized: "保存偏好并开启首节体验课"),
                            systemImage: "sparkles"
                        )
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(theme.solidForeground)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    profileOptionsLayout {
                        if hasModel {
                            Button {
                                preferences.triggerSelectionHaptic()
                                store.completeOnboarding(with: onboardingDraft)
                                startSample()
                            } label: {
                                Text("体验内置样课")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DS.Surface.inkSecondary)
                                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }

                        Button {
                            preferences.triggerSelectionHaptic()
                            store.completeOnboarding(with: onboardingDraft)
                            startPractice()
                        } label: {
                            Text("直接进入多语种自由陪练")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
            }
            .frame(maxWidth: 760)
            .padding(DS.Spacing.lg)
            .frame(maxWidth: .infinity)
        }
    }
}
