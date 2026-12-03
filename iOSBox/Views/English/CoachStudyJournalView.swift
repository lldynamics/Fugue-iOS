import FugueCore
import SwiftData
import SwiftUI

struct CoachStudyJournalView: View {
    let providers: [ProviderConfig]
    let consent: AIConsentGate
    var showKPIHeader: Bool = true
    var onStartTodayLesson: (() -> Void)? = nil
    var onExportedConversation: ((Conversation) -> Void)? = nil
    var onToast: ((String) -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var containerWidth: CGFloat = 0
    @State private var store = EnglishCoachStore.shared
    @State private var speechCoach = EnglishSpeechCoachService.shared
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var usesTwoColumnGrid: Bool {
        horizontalSizeClass == .regular
            && containerWidth >= 760
            && !dynamicTypeSize.isAccessibilitySize
    }

    private var completedFreeSessions: [CoachPracticeSession] {
        store.freePracticeSessions.filter { !$0.isResumable || $0.learnerTurnCount > 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            if showKPIHeader {
                HStack(spacing: DS.Spacing.sm) {
                    DSMetricTile(
                        title: String(localized: "连续打卡"),
                        value: String(localized: "\(store.currentStreakDays) 天"),
                        valueTint: theme.readableText
                    )
                    DSMetricTile(
                        title: String(localized: "累计微课"),
                        value: "\(store.journalEntries.count)"
                    )
                    DSMetricTile(
                        title: String(localized: "已独立用过"),
                        value: "\(store.independentlyUsedPhraseCount)",
                        valueTint: DS.StatusText.success
                    )
                }
            }

            if store.journalEntries.isEmpty && completedFreeSessions.isEmpty {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    Label("尚无学习日志记录", systemImage: "book.pages")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("每完成一节英语微课或多语种情景陪练，系统都会在此沉淀跟读匹配度、地道表达对照、音频用量明细与外教成长点评。")
                        .font(.subheadline)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineSpacing(3)
                    if let onStartTodayLesson {
                        Button(action: onStartTodayLesson) {
                            Text("前往今日英语开始练习")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.readableText)
                                .padding(.horizontal, 14)
                                .frame(minHeight: DS.TouchTarget.minimum)
                                .background(theme.softFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
            } else {
                if usesTwoColumnGrid && store.journalEntries.count >= 2 {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.lg, alignment: .top), count: 2),
                        spacing: DS.Spacing.lg
                    ) {
                        ForEach(store.journalEntries) { entry in
                            journalEntryCard(entry)
                        }
                    }
                } else {
                    ForEach(store.journalEntries) { entry in
                        journalEntryCard(entry)
                    }
                    .frame(maxWidth: usesTwoColumnGrid ? 820 : .infinity, alignment: .leading)
                }

                if !completedFreeSessions.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        Label("自由场景陪练归档 (\(completedFreeSessions.count))", systemImage: "person.2.wave.2")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)

                        if usesTwoColumnGrid && completedFreeSessions.count >= 2 {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.lg, alignment: .top), count: 2),
                                spacing: DS.Spacing.lg
                            ) {
                                ForEach(completedFreeSessions) { session in
                                    freeSessionLogCard(session)
                                }
                            }
                        } else {
                            ForEach(completedFreeSessions) { session in
                                freeSessionLogCard(session)
                            }
                            .frame(maxWidth: usesTwoColumnGrid ? 820 : .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
    }

    func journalEntryCard(_ entry: EnglishStudyLogEntry) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.xs) {
                Text(entry.dateKey)
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundStyle(theme.readableText)

                if let avg = entry.averagePronunciationScore {
                    DSBadge(
                        text: String(localized: "平均文本匹配度 \(avg)%"),
                        icon: "waveform",
                        style: .accent(.teal)
                    )
                }

                if entry.spokenTurnCount > 0 {
                    DSBadge(
                        text: String(localized: "开口 \(entry.spokenTurnCount) 轮"),
                        icon: "bubble.left.and.bubble.right.fill",
                        style: .neutral
                    )
                }
                Spacer()
            }

            Text(entry.lessonTitle)
                .font(.system(size: 18, weight: .bold, design: .serif))
                .foregroundStyle(.primary)

            HStack(alignment: .top, spacing: 8) {
                FugueSealMark(character: "評", size: 18, theme: theme)
                    .padding(.top, 2)
                Text(entry.tutorSummary)
                    .font(DS.Typography.prose(.subheadline, serif: preferences.literarySerifBody))
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))

            Text("跟读 \(entry.shadowingCompletedCount) 句 · 独立用过 \(entry.recordedPractice.usedPhrases.count) 个表达")
                .font(.caption)
            if entry.spokenTurnCount > entry.recordedPractice.learnerTurnIDs.count {
                Text("旧日志只保留了部分对话，独立用过的表达仅统计有原句可查的记录。")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }
            if !entry.newChunks.isEmpty {
                Text("本课见过").font(.caption.weight(.semibold))
                journalPhrases(entry.newChunks, locale: store.profile.accent.localeIdentifier)
            }
            if !entry.recordedPractice.usedPhrases.isEmpty {
                Text("已独立用过").font(.caption.weight(.semibold))
                journalPhrases(entry.recordedPractice.usedPhrases, locale: store.profile.accent.localeIdentifier)
            }

            if !entry.recastPairs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("表达升格对照")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DS.Surface.inkSecondary)

                    ForEach(entry.recastPairs) { pair in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("原句：\(pair.learnerSaid)")
                                .font(.caption)
                                .foregroundStyle(DS.Surface.inkSecondary)
                            HStack {
                                Text("地道：\(pair.nativeVersion)")
                                    .font(.system(size: 14, weight: .semibold, design: .serif))
                                    .foregroundStyle(DS.AccentTheme.teal.readableText)
                                Spacer()
                                Button {
                                    speechCoach.speakWithPreferences(
                                        pair.nativeVersion,
                                        localeIdentifier: store.profile.accent.localeIdentifier,
                                        slow: false,
                                        providers: providers,
                                        gate: consent
                                    )
                                } label: {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.caption)
                                        .foregroundStyle(DS.AccentTheme.teal.readableText)
                                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("朗读地道表达")
                            }
                            if !pair.note.isEmpty {
                                Text(pair.note)
                                    .font(.caption2)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                        .padding(8)
                        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    }
                }
            }

            CoachSessionUsageRow(sessionID: entry.lessonID)
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func freeSessionLogCard(_ session: CoachPracticeSession) -> some View {
        let locale = EnglishSpeechCoachService.speechLocaleIdentifier(for: session.profile.language)
        let recasts = session.turns.filter { $0.speaker == .learner && ($0.nativeRecast?.isEmpty == false) }

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.xs) {
                DSBadge(text: session.profile.languageName, style: .accent(theme))
                DSBadge(text: session.profile.level.rawValue.uppercased(), style: .neutral)
                if session.callSeconds > 0 {
                    DSBadge(
                        text: Duration.seconds(Int(session.callSeconds)).formatted(.time(pattern: .minuteSecond)),
                        icon: "waveform",
                        style: .neutral
                    )
                }
                Spacer()
                Text(session.createdAt, style: .date)
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            Text(session.displayTitle)
                .font(.system(size: 17, weight: .bold, design: .serif))
                .foregroundStyle(.primary)

            if let summary = session.tutorSummary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            ForEach(recasts.prefix(4)) { turn in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("原话：\(turn.text)")
                            .font(.caption2)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        if let recast = turn.nativeRecast {
                            Text("地道：\(recast)")
                                .font(.system(size: 13.5, weight: .semibold, design: .serif))
                                .foregroundStyle(DS.AccentTheme.teal.readableText)
                        }
                        if let correction = turn.grammarCorrection, !correction.isEmpty {
                            Text(correction)
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    Spacer()
                    if let recast = turn.nativeRecast {
                        Button {
                            speechCoach.speakWithPreferences(
                                recast,
                                localeIdentifier: locale,
                                slow: false,
                                providers: providers,
                                gate: consent
                            )
                        } label: {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption)
                                .foregroundStyle(DS.AccentTheme.teal.readableText)
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            CoachSessionUsageRow(sessionID: session.id)

            HStack(spacing: DS.Spacing.sm) {
                Button {
                    let target = EnglishTutorLLMService.resolveTutorTarget(
                        preferredID: store.profile.preferredTargetID,
                        providers: providers
                    )?.target
                    if let exported = try? store.exportFreeSessionToConversation(session, target: target, in: modelContext) {
                        onToast?(String(localized: "已导出到主对话列表"))
                        onExportedConversation?(exported)
                    }
                } label: {
                    Label("转为普通对话继续深聊", systemImage: "bubble.left.and.text.bubble.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(theme.softFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    store.deleteFreePracticeSession(id: session.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除该条陪练记录")
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private func journalPhrases(_ phrases: [String], locale: String) -> some View {
        WrappingWordFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(phrases, id: \.self) { phrase in
                Button {
                    speechCoach.speakWithPreferences(
                        phrase,
                        localeIdentifier: locale,
                        slow: false,
                        providers: providers,
                        gate: consent
                    )
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "speaker.wave.2")
                            .font(.caption2)
                        Text(phrase)
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(DS.Surface.subtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct CoachSessionUsageRow: View {
    let sessionID: UUID
    @Query private var records: [RequestRecord]

    init(sessionID: UUID) {
        self.sessionID = sessionID
        _records = Query(filter: #Predicate<RequestRecord> { $0.conversationID == sessionID }, sort: \.startedAt)
    }

    var body: some View {
        let stages: [RequestKind] = [.practiceVoice, .practiceTranscription, .practiceReview, .studyGeneration]
        let billed = records.filter { stages.contains($0.kind) }
        if !billed.isEmpty {
            let costs = RequestLedger.costs(billed)
            let costSummary = costs.keys.sorted().compactMap { key in
                costs[key].map { RequestLedger.costText($0, currency: key) }
            }.joined(separator: " + ")
            let inTokens = billed.compactMap(\.promptTokens).reduce(0, LLMUsage.saturatedSum)
            let outTokens = billed.compactMap(\.completionTokens).reduce(0, LLMUsage.saturatedSum)

            HStack(spacing: 6) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
                Text("陪练与复盘 \(billed.count) 次 · 输入 \(inTokens) / 输出 \(outTokens) tok")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(DS.Surface.inkSecondary)
                if !costSummary.isEmpty {
                    Spacer()
                    Text(costSummary)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                }
            }
        }
    }
}
