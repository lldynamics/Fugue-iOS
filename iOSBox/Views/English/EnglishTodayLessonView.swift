import SwiftData
import SwiftUI

struct EnglishTodayLessonView: View {
    let providers: [ProviderConfig]
    let consent: AIConsentGate
    let isGeneratingLesson: Bool
    let coachingDrillID: UUID?
    let isArchivingLesson: Bool
    let hasReadyModel: Bool
    let onGenerateLesson: (String?) -> Void
    let onLoadSample: () -> Void
    let onResumeLesson: (EnglishDailyLesson) -> Void
    let onShowCustomTopic: () -> Void
    let onShowQuickKeySetup: () -> Void
    let onEvaluateDrill: (UUID, ShadowingEvaluationSummary) -> Void
    let onRequestDrillCoach: (EnglishShadowingDrill) -> Void
    let onOpenStudio: (CoachPracticeMode) -> Void
    let onArchiveLesson: (EnglishDailyLesson) -> Void
    let onToast: (String) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var store = CoachRuntime.shared
    @State private var speechCoach = CoachSpeechRuntime.shared
    @State private var preferences = AppPreferences.shared
    @State private var containerWidth: CGFloat = 0

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var usesTwoColumnDesk: Bool {
        horizontalSizeClass == .regular
            && containerWidth >= 760
            && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            todayStatusHeader

            if !store.pausedLessons.isEmpty {
                Menu {
                    ForEach(store.pausedLessons) { lesson in
                        Button { onResumeLesson(lesson) } label: {
                            Text(verbatim: lesson.title)
                            Text(lesson.createdAt.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                } label: {
                    Label("继续未完成的微课", systemImage: "arrow.uturn.backward.circle")
                        .frame(minHeight: DS.TouchTarget.minimum)
                }
                .hoverEffect(.highlight)
                .disabled(isGeneratingLesson || isArchivingLesson)
            }

            if isGeneratingLesson {
                VStack(spacing: DS.Spacing.md) {
                    ProgressView()
                    Text("AI 外教正在翻阅你的学情记忆与薄弱词，定制今日专属微课…")
                        .font(.subheadline)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.xl)
            } else if let lesson = store.activeLesson {
                if usesTwoColumnDesk {
                    HStack(alignment: .top, spacing: DS.Spacing.xl) {
                        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                            scenarioHeroCard(lesson)
                            chunksSection(lesson)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                            shadowingSection(lesson)
                            roleplayAndArchiveCard(lesson)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("coach.today.twoColumnDesk")
                } else {
                    scenarioHeroCard(lesson)
                    chunksSection(lesson)
                    shadowingSection(lesson)
                    roleplayAndArchiveCard(lesson)
                }
            } else {
                emptyLessonStartCard
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            containerWidth = newWidth
        }
    }

    private var todayStatusHeader: some View {
        HStack(spacing: DS.Spacing.xs) {
            DSBadge(
                text: store.currentStreakDays > 0
                    ? String(localized: "连续 \(store.currentStreakDays) 天")
                    : String(localized: "第 \(store.nextDayNumber) 课"),
                icon: store.currentStreakDays > 0 ? "flame.fill" : "calendar",
                style: .accent(theme)
            )

            DSBadge(text: store.profile.level.title, style: .neutral)
            DSBadge(text: store.profile.accent == .us ? "US" : "UK", icon: "speaker.wave.2", style: .neutral)

            Spacer()

            Menu {
                Button {
                    onGenerateLesson(nil)
                } label: {
                    Label("AI 重新排一节新微课", systemImage: "arrow.triangle.2.circlepath")
                }

                Button(action: onShowCustomTopic) {
                    Label("指定今日想练的场景…", systemImage: "text.bubble")
                }

                Divider()

                Button {
                    store.profile.difficultyAdjustment = max(-2, store.profile.difficultyAdjustment - 1)
                    onGenerateLesson("Please make sentences shorter, clearer, and slightly easier.")
                } label: {
                    Label("觉得偏难 · 调低难度重排", systemImage: "arrow.down.right.circle")
                }

                Button {
                    store.profile.difficultyAdjustment = min(2, store.profile.difficultyAdjustment + 1)
                    onGenerateLesson("Please elevate idiomatic richness and natural speed.")
                } label: {
                    Label("觉得轻松 · 提高难度重排", systemImage: "arrow.up.right.circle")
                }

                Divider()

                Button(action: onLoadSample) {
                    Label("加载内置互动示例微课", systemImage: "doc.richtext")
                }
            } label: {
                Label("排课微调", systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: DS.TouchTarget.minimum)
                    .background(DS.Surface.card, in: Capsule())
                    .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
            }
            .hoverEffect(.highlight)
            .disabled(isGeneratingLesson || isArchivingLesson)
        }
    }

    private var emptyLessonStartCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(spacing: 10) {
                FugueSealMark(character: "課", size: 28, theme: theme)
                VStack(alignment: .leading, spacing: 2) {
                    Text("准备好开始今天的英语开口了吗？")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("包含 3 个高频地道短语、阶梯逐词跟读对照与双模情景实战。")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if !store.memory.weakWords.isEmpty || !store.memory.grammarBlindspots.isEmpty {
                Text("将自动融合复习你近期记录的 \(store.memory.weakWords.count) 个跟读练习词与 \(store.memory.grammarBlindspots.count) 处表达盲区。")
                    .font(.caption)
                    .foregroundStyle(theme.readableText)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            cardActionButton(font: .subheadline.weight(.bold), foreground: theme.solidForeground, fill: theme.solidFill, minHeight: 46) {
                onGenerateLesson(nil)
            } label: {
                Label("AI 动态生成今日微课", systemImage: "sparkles")
            }

            HStack(spacing: DS.Spacing.sm) {
                cardActionButton(action: onLoadSample) {
                    Label("体验示例微课", systemImage: "play.circle")
                }

                if !hasReadyModel {
                    cardActionButton(foreground: theme.readableText, fill: theme.softFill, action: onShowQuickKeySetup) {
                        Label("连接模型", systemImage: "plus.circle")
                    }
                }
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func scenarioHeroCard(_ lesson: EnglishDailyLesson) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Text("DAY \(lesson.dayNumber) · \(lesson.dateKey)")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(theme.readableText)
                Spacer()
                if lesson.isCompleted {
                    DSBadge(text: "已记入日志", icon: "checkmark.seal.fill", style: .accent(.teal))
                }
            }

            Text(lesson.title)
                .font(.system(.title2, design: .serif, weight: .bold))
                .foregroundStyle(.primary)

            if !lesson.scenarioBrief.isEmpty {
                Text(lesson.scenarioBrief)
                    .font(DS.Typography.prose(.subheadline, serif: preferences.literarySerifBody))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .lineSpacing(4)
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "target")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(theme.readableText)
                    .padding(.top, 2)
                Text("实战目标：\(lesson.roleplayMission)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    @ViewBuilder
    private func chunksSection(_ lesson: EnglishDailyLesson) -> some View {
        if !lesson.chunks.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Label("今日地道语块 (\(lesson.chunks.count))", systemImage: "quote.opening")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                ForEach(lesson.chunks) { chunk in
                    chunkCard(
                        chunk,
                        usedIndependently: lesson.activatedPhrases.contains {
                            $0.caseInsensitiveCompare(chunk.phrase) == .orderedSame
                        }
                    )
                }
            }
        }
    }

    private func chunkCard(_ chunk: EnglishLessonChunk, usedIndependently: Bool) -> some View {
        let inSRS = store.reviewCards.contains {
            $0.language == "en" && $0.expression.caseInsensitiveCompare(chunk.phrase) == .orderedSame && $0.due != nil
        }

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chunk.phrase)
                        .font(.system(.headline, design: .serif, weight: .bold))
                        .foregroundStyle(.primary)
                    if usedIndependently {
                        Label("已独立用过", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(DS.StatusText.success)
                    }
                    if !chunk.phonetic.isEmpty {
                        Text(chunk.phonetic)
                            .font(.caption.monospaced())
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                }
                Spacer()
                HStack(spacing: 4) {
                    chunkCircleButton(
                        systemImage: "speaker.wave.2.fill",
                        foreground: theme.readableText,
                        fill: theme.softFill,
                        label: String(localized: "朗读短语 \(chunk.phrase)")
                    ) {
                        speakChunk(chunk.phrase)
                    }

                    chunkCircleButton(
                        systemImage: "tortoise.fill",
                        foreground: .primary,
                        fill: DS.Surface.subtle,
                        label: String(localized: "慢速朗读短语 \(chunk.phrase)")
                    ) {
                        speakChunk(chunk.phrase, slow: true)
                    }

                    chunkCircleButton(
                        systemImage: inSRS ? "bookmark.fill" : "bookmark",
                        foreground: inSRS ? DS.AccentTheme.teal.readableText : .primary,
                        fill: inSRS ? DS.AccentTheme.teal.softFill : DS.Surface.subtle,
                        label: inSRS ? String(localized: "移出间隔复习 \(chunk.phrase)") : String(localized: "加入间隔复习 \(chunk.phrase)")
                    ) {
                        preferences.triggerSelectionHaptic()
                        if let existing = store.reviewCards.first(where: { $0.expression.caseInsensitiveCompare(chunk.phrase) == .orderedSame }) {
                            store.removeReviewCard(id: existing.id)
                            onToast(String(localized: "已从间隔复习池移除"))
                        } else {
                            store.promoteChunkToReviewCard(chunk)
                            onToast(String(localized: "已加入间隔复习池"))
                        }
                    }
                }
            }

            Text(chunk.meaningZh)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            if !chunk.usageTip.isEmpty {
                Text(chunk.usageTip)
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            if !chunk.chinglishTrap.isEmpty {
                Label("避坑：\(chunk.chinglishTrap)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(DS.AccentTheme.amber.readableText)
            }

            if !chunk.nativeExample.isEmpty {
                Button {
                    speakChunk(chunk.nativeExample)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill")
                                .font(.system(.caption2))
                                .foregroundStyle(theme.readableText)
                            Text(chunk.nativeExample)
                                .font(.system(.subheadline, design: .serif, weight: .medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                        if !chunk.exampleZh.isEmpty {
                            Text(chunk.exampleZh)
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private func roleplayAndArchiveCard(_ lesson: EnglishDailyLesson) -> some View {
        let supportsRealtime = providers.contains(where: LiveVoicePolicy.supports)
        return VStack(alignment: .leading, spacing: DS.Spacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("双模情景实战与日志归档")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Text("跟读已练 \(lesson.completedDrillCount)/\(lesson.drills.count) 句 · 实战对话 \(lesson.learnerTurnCount) 轮 · 独立用过 \(lesson.activatedPhrases.count) 个表达")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            HStack(spacing: DS.Spacing.sm) {
                cardActionButton(font: .subheadline.weight(.bold), foreground: theme.solidForeground, fill: theme.solidFill, minHeight: 48) {
                    preferences.triggerSelectionHaptic()
                    onOpenStudio(supportsRealtime ? .realtime : .turnBased)
                } label: {
                    Label(supportsRealtime ? String(localized: "实时语音实战") : String(localized: "进入情景实战"), systemImage: "waveform.and.mic")
                }

                if supportsRealtime {
                    cardActionButton(font: .subheadline.weight(.semibold), minHeight: 48) {
                        preferences.triggerSelectionHaptic()
                        onOpenStudio(.turnBased)
                    } label: {
                        Label("回合精练", systemImage: "text.bubble")
                    }
                }
            }

            cardActionButton {
                onArchiveLesson(lesson)
            } label: {
                HStack(spacing: 6) {
                    if isArchivingLesson { ProgressView().controlSize(.small) }
                    else { Image(systemName: "book.closed.fill") }
                    Text(lesson.isCompleted ? String(localized: "更新本课日志摘要") : String(localized: "完成今日训练并记入学习日志"))
                }
            }
            .disabled(isArchivingLesson)
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func speakChunk(_ text: String, slow: Bool = false) {
        preferences.triggerSelectionHaptic()
        speechCoach.speakWithPreferences(
            text,
            localeIdentifier: store.profile.accent.localeIdentifier,
            slow: slow,
            providers: providers,
            gate: consent
        )
    }

    private func shadowingSection(_ lesson: EnglishDailyLesson) -> some View {
        EnglishShadowingSectionView(
            drills: lesson.drills,
            accent: store.profile.accent,
            coachingDrillID: coachingDrillID,
            onEvaluateDrill: onEvaluateDrill,
            onRequestAICoach: onRequestDrillCoach
        )
    }

    private func cardActionButton<Label: View>(font: Font = .caption.weight(.semibold), foreground: Color = .primary,
                                              fill: Color = DS.Surface.subtle, minHeight: CGFloat = DS.TouchTarget.minimum,
                                              action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label()
                .font(font)
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity, minHeight: minHeight)
                .background(fill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func chunkCircleButton(
        systemImage: String,
        foreground: Color,
        fill: Color,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                .background(fill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(label)
    }
}
