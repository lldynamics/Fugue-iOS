import SwiftData
import SwiftUI

struct FreeLanguagePracticeView: View {
    let providers: [ProviderConfig]
    let onLaunchSession: (UUID, CoachPracticeMode) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var containerWidth: CGFloat = 0
    @State private var store = CoachRuntime.shared
    @State private var preferences = AppPreferences.shared
    @State private var profile: PracticeProfile
    @State private var preferredMode: CoachPracticeMode = .realtime
    @State private var visibleSessionCount = 12
    @FocusState private var isTypingScene: Bool

    private static let profileKey = "model.voicePractice.profile"

    init(
        providers: [ProviderConfig],
        onLaunchSession: @escaping (UUID, CoachPracticeMode) -> Void
    ) {
        self.providers = providers
        self.onLaunchSession = onLaunchSession
        let saved = UserDefaults.standard.data(forKey: Self.profileKey)
            .flatMap { try? JSONDecoder().decode(PracticeProfile.self, from: $0) }
            ?? PracticeProfile()
        _profile = State(initialValue: saved)
    }

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var hasRealtimeProvider: Bool { providers.contains(where: LiveVoicePolicy.supports) }
    private var practiceRowLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xs))
            : AnyLayout(HStackLayout(spacing: DS.Spacing.sm))
    }

    private var usesTwoColumnDesk: Bool {
        horizontalSizeClass == .regular
            && containerWidth >= 760
            && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        let due = store.dueReviewCards(forLanguage: profile.language, limit: 2)
        let hasRightColumnContent = store.resumableFreeSession != nil || !store.freePracticeSessions.isEmpty

        Group {
            if usesTwoColumnDesk && hasRightColumnContent {
                HStack(alignment: .top, spacing: DS.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                        scenarioSetupCard
                        if !due.isEmpty {
                            dueExpressionsPreviewCard(due)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                    VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                        if let paused = store.resumableFreeSession {
                            resumableBanner(paused)
                        }
                        if !store.freePracticeSessions.isEmpty {
                            recentSessionsSection
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    if let paused = store.resumableFreeSession {
                        resumableBanner(paused)
                    }

                    scenarioSetupCard

                    if !due.isEmpty {
                        dueExpressionsPreviewCard(due)
                    }

                    if !store.freePracticeSessions.isEmpty {
                        recentSessionsSection
                    }
                }
                .frame(maxWidth: usesTwoColumnDesk ? 760 : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        .onAppear {
            if !hasRealtimeProvider {
                preferredMode = .turnBased
            }
        }
    }

    private func resumableBanner(_ paused: CoachPracticeSession) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                DSIconTile(systemImage: "waveform", tint: theme.readableText, size: 36, cornerRadius: DS.Radius.sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text("继续上次未完陪练")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                    Text("\(paused.profile.languageName) · \(paused.displayTitle)（已开口 \(paused.learnerTurnCount) 轮）")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
                Spacer()
            }

            practiceRowLayout {
                Button {
                    onLaunchSession(paused.id, hasRealtimeProvider ? paused.lastMode : .turnBased)
                } label: {
                    Label("继续练习", systemImage: "play.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(theme.solidForeground)
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("practice.resume")

                Button {
                    store.finishPausedFreeSession(sessionID: paused.id)
                } label: {
                    Text("归档结束")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var scenarioSetupCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(spacing: 10) {
                FugueSealMark(character: "練", size: 26, theme: theme)
                VStack(alignment: .leading, spacing: 2) {
                    Text("8 语种自由场景口语陪练")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("不生成主列表杂项聊天，自动融合该语种到期复习卡并在结课后沉淀地道表达。")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            settingRow("练习语言") {
                Picker("练习语言", selection: $profile.language) {
                    ForEach(PracticeProfile.languages, id: \.self) { code in
                        Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(code)
                    }
                }
                .tint(.primary)
            }

            segmentedSettingRow("目标水平", pickerTitle: "口语水平", selection: $profile.level, maxWidth: 220) {
                ForEach(EnglishProficiencyLevel.allCases) { level in
                    Text(level.rawValue.uppercased()).tag(level)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                practiceRowLayout {
                    Text("情景设定")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                    if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                    Menu {
                        ForEach(PracticeProfile.scenes, id: \.self) { preset in
                            Button(preset) {
                                profile.scene = preset
                                isTypingScene = false
                            }
                        }
                    } label: {
                        Text("常用场景模板")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.readableText)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                }

                TextField("想练什么场景？（如：在东京居酒屋点单、向房东报修空调…）", text: $profile.scene, axis: .vertical)
                    .lineLimit(2...4)
                    .focused($isTypingScene)
                    .padding(10)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .accessibilityIdentifier("practice.scene")
                    .onChange(of: profile.scene) { _, val in
                        if val.count > 240 { profile.scene = String(val.prefix(240)) }
                    }
            }

            segmentedSettingRow("开练模式", pickerTitle: "开练模式", selection: $preferredMode) {
                ForEach(CoachPracticeMode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }

            if !hasRealtimeProvider {
                Label(
                    "实时语音需要 OpenAI 或 Google Gemini 官方账号；未配置时可使用任意模型进行「回合精练」。",
                    systemImage: "info.circle"
                )
                .font(.caption2)
                .foregroundStyle(DS.Surface.inkSecondary)
            }

            if preferredMode == .realtime {
                segmentedSettingRow("通话纠错", pickerTitle: "纠错时机", selection: $profile.correctDuringCall) {
                    Text("课后复盘").tag(false)
                    Text("当场提示").tag(true)
                }

                segmentedSettingRow("发言方式", pickerTitle: "发言方式", selection: $profile.tapToTalk) {
                    Text("自动插话").tag(false)
                    Text("点按轮流说").tag(true)
                }
                .accessibilityIdentifier("practice.turnMode")
            }

            Button {
                isTypingScene = false
                startNewFreeSession()
            } label: {
                Label(
                    preferredMode == .realtime ? String(localized: "开始实时语音练习") : String(localized: "开始回合精练"),
                    systemImage: preferredMode == .realtime ? "waveform" : "text.bubble.fill"
                )
                .font(.subheadline.weight(.bold))
                .foregroundStyle(theme.solidForeground)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(theme.solidFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(profile.trimmedScene.isEmpty)
            .accessibilityIdentifier("practice.start")
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)
    }

    private func settingRow<Control: View>(_ title: LocalizedStringKey, @ViewBuilder control: () -> Control) -> some View {
        practiceRowLayout {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(DS.Surface.inkSecondary)
            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func segmentedSettingRow<Selection: Hashable, Content: View>(
        _ title: LocalizedStringKey, pickerTitle: LocalizedStringKey, selection: Binding<Selection>,
        maxWidth: CGFloat = 200, @ViewBuilder content: () -> Content
    ) -> some View {
        settingRow(title) {
            let picker = Picker(pickerTitle, selection: selection, content: content)
            if dynamicTypeSize.isAccessibilitySize {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
                    .frame(maxWidth: maxWidth)
            }
        }
    }

    private func dueExpressionsPreviewCard(_ due: [CoachReviewCard]) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Label("本次将自然融入复习 (\(due.count))", systemImage: "clock.badge.checkmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(theme.readableText)
            ForEach(due) { card in
                practiceRowLayout {
                    Text(card.expression)
                        .font(.system(.subheadline, design: .serif, weight: .semibold))
                    if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                    Text(card.note)
                        .font(.caption2)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var recentSessionsSection: some View {
        LazyVStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text("近期自由陪练 (\(store.freePracticeSessions.count))")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)

            ForEach(store.freePracticeSessions.prefix(visibleSessionCount)) { session in
                Button {
                    onLaunchSession(session.id, session.lastMode)
                } label: {
                    practiceRowLayout {
                        VStack(alignment: .leading, spacing: 3) {
                            practiceRowLayout {
                                DSBadge(text: session.profile.languageName, style: .neutral)
                                Text(session.displayTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            }
                            Text("开口 \(session.learnerTurnCount) 轮 · \(session.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                        if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                        DSBadge(
                            text: session.isResumable ? String(localized: "进行中") : String(localized: "已完成"),
                            style: session.isResumable ? .accent(theme) : .neutral
                        )
                        if !dynamicTypeSize.isAccessibilitySize {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Spacing.md)
                    .background(DS.Surface.card, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous).strokeBorder(DS.Surface.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("practice.record")
            }
            if store.freePracticeSessions.count > visibleSessionCount {
                Button("显示更多") {
                    visibleSessionCount += 12
                }
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
            }
        }
    }

    private func startNewFreeSession() {
        var clean = profile
        clean.scene = profile.trimmedScene
        if let encoded = try? JSONEncoder().encode(clean) {
            UserDefaults.standard.set(encoded, forKey: Self.profileKey)
        }
        let greeting = preferredMode == .turnBased ? CoachTutorPrompts.defaultOpeningGreeting(for: clean) : nil
        let created = store.createFreePracticeSession(
            profile: clean,
            mode: preferredMode,
            initialTutorGreeting: greeting
        )
        onLaunchSession(created.id, preferredMode)
    }
}
