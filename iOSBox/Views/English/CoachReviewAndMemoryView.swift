import SwiftData
import SwiftUI

struct CoachReviewAndMemoryView: View {
    let providers: [ProviderConfig]
    let consent: AIConsentGate
    let onEditProfile: () -> Void
    let onEditTutorNotes: () -> Void
    let onAddWeakWord: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var containerWidth: CGFloat = 0
    @State private var store = CoachRuntime.shared
    @State private var speechCoach = CoachSpeechRuntime.shared
    @State private var preferences = AppPreferences.shared
    @State private var selectedLanguageFilter: String = "all"
    @State private var cardPendingDeletion: CoachReviewCard?
    @State private var justRequeuedCardID: UUID?

    private var theme: DS.AccentTheme { preferences.accentTheme }
    private var usesTwoColumnDesk: Bool {
        horizontalSizeClass == .regular
            && containerWidth >= 760
            && !dynamicTypeSize.isAccessibilitySize
    }

    private var availableCardLanguages: [String] {
        var seen = Set<String>()
        return store.reviewCards.compactMap { card in
            let code = card.language
            guard !code.isEmpty, seen.insert(code.lowercased()).inserted else { return nil }
            return code
        }
    }

    private var filteredCards: [CoachReviewCard] {
        let base: [CoachReviewCard] = {
            guard selectedLanguageFilter != "all" else { return store.reviewCards }
            return store.reviewCards.filter { $0.language.caseInsensitiveCompare(selectedLanguageFilter) == .orderedSame }
        }()
        return base.sorted { lhs, rhs in
            let lhsRank = lhs.isDueNow ? 0 : (lhs.due == nil ? 1 : 2)
            let rhsRank = rhs.isDueNow ? 0 : (rhs.due == nil ? 1 : 2)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if let ld = lhs.due, let rd = rhs.due, ld != rd { return ld < rd }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var body: some View {
        Group {
            if usesTwoColumnDesk {
                HStack(alignment: .top, spacing: DS.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DS.Spacing.lg) { srsReviewSection }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: DS.Spacing.lg) { memoryCardsColumn }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    srsReviewSection
                    memoryCardsColumn
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        .confirmationDialog(
            "确认移除这条复习卡？",
            isPresented: Binding(get: { cardPendingDeletion != nil }, set: { if !$0 { cardPendingDeletion = nil } }),
            titleVisibility: .visible,
            presenting: cardPendingDeletion
        ) { card in
            Button("移除复习卡", role: .destructive) {
                store.removeReviewCard(id: card.id)
                cardPendingDeletion = nil
            }
            Button("取消", role: .cancel) {
                cardPendingDeletion = nil
            }
        } message: { card in
            Text("「\(card.expression)」的间隔复习记录将被删除。")
        }
    }

    @ViewBuilder
    private var memoryCardsColumn: some View {
        profileOverviewCard
        tutorNotesCard
        weakWordsCard
        grammarBlindspotsCard
    }

    private func capsuleButton<Label: View>(font: Font = .caption.weight(.semibold), foreground: Color = .primary,
                                            fill: Color = DS.Surface.subtle, horizontalPadding: CGFloat = 12,
                                            action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label().font(font).foregroundStyle(foreground).padding(.horizontal, horizontalPadding)
                .frame(minHeight: DS.TouchTarget.minimum).background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func iconTouchButton(_ systemImage: String, font: Font = .caption, foreground: Color = DS.Surface.inkSecondary,
                                 fill: Color? = nil, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage).font(font).foregroundStyle(foreground)
                .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                .background { if let fill { Circle().fill(fill) } }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - 1. Cross-Provider Multi-Language SRS Review Pool

    private var srsReviewSection: some View {
        let dueNow = store.dueReviewCards(forLanguage: selectedLanguageFilter == "all" ? nil : selectedLanguageFilter, limit: 50)
        let languages = availableCardLanguages
        let cards = filteredCards
        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("跨账号间隔复习池 (\(store.reviewCards.count))", systemImage: "rectangle.stack.badge.play")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if !dueNow.isEmpty {
                    DSBadge(text: String(localized: "待复习 \(dueNow.count)"), icon: "bell.badge.fill", style: .accent(theme))
                }
            }

            if languages.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DS.Spacing.xs) {
                        filterPill(code: "all", title: String(localized: "全部语种"))
                        ForEach(languages, id: \.self) { code in
                            filterPill(code: code, title: Locale.current.localizedString(forIdentifier: code) ?? code)
                        }
                    }
                }
            }

            if cards.isEmpty {
                Text("微课中收藏的地道语块与自由陪练复盘提取的表达都会汇集于此，按 1 / 3 / 7 / 14 / 30 天科学间隔跨账号通用复习。")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            } else {
                ForEach(cards) { card in
                    reviewCardRow(card)
                }
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private func filterPill(code: String, title: String) -> some View {
        let active = selectedLanguageFilter == code
        return capsuleButton(foreground: active ? theme.solidForeground : .primary, fill: active ? theme.solidFill : DS.Surface.subtle) {
            selectedLanguageFilter = code
        } label: {
            Text(title)
        }
    }

    private func reviewCardRow(_ card: CoachReviewCard) -> some View {
        let isScheduled = card.due != nil
        let isDue = card.isDueNow
        let locale = card.language == "en"
            ? store.profile.accent.localeIdentifier
            : CoachSpeechRuntime.speechLocaleIdentifier(for: card.language)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        DSBadge(text: Locale.current.localizedString(forIdentifier: card.language) ?? card.language, style: .neutral)
                        if isDue {
                            DSBadge(text: "今日待练", style: .accent(theme))
                        } else if let due = card.due {
                            Text("下次：\(due.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption2)
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                        if card.successes > 0 {
                            Text("掌握 \(min(card.successes, 5))/5")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DS.AccentTheme.teal.readableText)
                        }
                    }
                    Text(card.expression)
                        .font(.system(size: 16, weight: .bold, design: .serif))
                        .foregroundStyle(.primary)
                }
                Spacer()
                iconTouchButton("speaker.wave.2.fill", foreground: theme.readableText, accessibilityLabel: String(localized: "朗读复习表达 \(card.expression)")) {
                    speechCoach.speakWithPreferences(
                        card.expression, localeIdentifier: locale, slow: false, providers: providers, gate: consent
                    )
                }
            }

            if !card.note.isEmpty {
                Text(card.note)
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            if !card.quote.isEmpty {
                Text("原境：\(card.quote)")
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .lineLimit(2)
            }

            if justRequeuedCardID == card.id {
                Label("已重置复习间隔，明天将继续巩固", systemImage: "arrow.clockwise.circle.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(theme.readableText)
            }

            HStack(spacing: DS.Spacing.xs) {
                if isDue {
                    capsuleButton(font: .caption2.weight(.semibold), foreground: DS.AccentTheme.teal.readableText, fill: DS.AccentTheme.teal.softFill) {
                        if justRequeuedCardID == card.id { justRequeuedCardID = nil }
                        store.rateReviewCard(cardID: card.id, recalled: true)
                    } label: {
                        Label("已掌握 · 推迟", systemImage: "checkmark.circle.fill")
                    }

                    capsuleButton(font: .caption2.weight(.semibold), fill: DS.Surface.card) {
                        store.rateReviewCard(cardID: card.id, recalled: false)
                        justRequeuedCardID = card.id
                        let targetID = card.id
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.2))
                            if justRequeuedCardID == targetID {
                                justRequeuedCardID = nil
                            }
                        }
                    } label: {
                        Text("再巩固")
                    }
                } else {
                    capsuleButton(
                        font: .caption2.weight(.semibold),
                        foreground: isScheduled ? DS.Surface.inkSecondary : theme.readableText,
                        fill: isScheduled ? DS.Surface.card : theme.softFill
                    ) {
                        store.setReviewCardScheduled(!isScheduled, cardID: card.id)
                    } label: {
                        Text(isScheduled ? String(localized: "暂停复习") : String(localized: "加入复习计划"))
                    }
                    .accessibilityIdentifier("practice.schedule")
                }

                Spacer()

                iconTouchButton("trash", accessibilityLabel: String(localized: "移除复习卡 \(card.expression)")) {
                    cardPendingDeletion = card
                }
            }
        }
        .padding(10)
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }

    // MARK: - 2. English Profile & Persistent Memory

    private var profileOverviewCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("英语微课学习档案", systemImage: "person.text.rectangle")
                    .font(.subheadline.weight(.bold))
                Spacer()
                capsuleButton(foreground: theme.readableText, fill: theme.softFill, action: onEditProfile) {
                    Text("编辑偏好")
                }
            }

            Text("\(store.profile.level.title) · \(store.profile.goal.title) · \(store.profile.accent.title) · 每日 \(store.profile.dailyMinutes) 分钟")
                .font(.caption)
                .foregroundStyle(DS.Surface.inkSecondary)

            if !store.profile.customInterest.isEmpty {
                Text("关注话题：\(store.profile.customInterest)")
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var tutorNotesCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("外教学情长期画像", systemImage: "brain.head.profile")
                    .font(.subheadline.weight(.bold))
                Spacer()
                capsuleButton(action: onEditTutorNotes) {
                    Text("编辑备注")
                }
            }

            Text(
                store.memory.tutorNotes.isEmpty
                    ? String(localized: "完成微课结课后，AI 外教会在此自动归纳你的语感优势与待强化细节；你也可以手动补充希望外教重点关注的方向。")
                    : store.memory.tutorNotes
            )
            .font(DS.Typography.prose(.subheadline, serif: preferences.literarySerifBody))
            .foregroundStyle(store.memory.tutorNotes.isEmpty ? DS.Surface.inkSecondary : .primary)
            .lineSpacing(4)
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var weakWordsCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Label("跟读练习词本 (\(store.memory.weakWords.count))", systemImage: "ear.badge.waveform")
                    .font(.subheadline.weight(.bold))
                Spacer()
                capsuleButton(foreground: theme.readableText, fill: theme.softFill, horizontalPadding: 10, action: onAddWeakWord) {
                    Label("添加", systemImage: "plus")
                }
            }

            if store.memory.weakWords.isEmpty {
                Text("跟读时未匹配到的单词会自动收录于此，并在后续每日微课中自然复现。")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            } else {
                ForEach(store.memory.weakWords) { item in
                    HStack(spacing: DS.Spacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.word)
                                    .font(.system(size: 16, weight: .bold, design: .serif))
                                    .foregroundStyle(.primary)
                                DSBadge(text: String(localized: "偏差 \(item.missCount) 次"), style: .accent(.vermilion))
                            }
                            if !item.heardAs.isEmpty {
                                Text("曾被识别为：\(item.heardAs.joined(separator: " / "))")
                                    .font(.caption2)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        }
                        Spacer()
                        iconTouchButton("tortoise.fill", foreground: theme.readableText, fill: theme.softFill, accessibilityLabel: String(localized: "慢速示范 \(item.word)")) {
                            speechCoach.speakWithPreferences(
                                item.word, localeIdentifier: store.profile.accent.localeIdentifier, slow: true, providers: providers, gate: consent
                            )
                        }

                        iconTouchButton("checkmark.circle", font: .subheadline, accessibilityLabel: String(localized: "标记已掌握并移除 \(item.word)")) {
                            store.removeWeakWord(id: item.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }

    private var grammarBlindspotsCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Label("语法与中式表达盲区 (\(store.memory.grammarBlindspots.count))", systemImage: "pencil.and.outline")
                .font(.subheadline.weight(.bold))

            if store.memory.grammarBlindspots.isEmpty {
                Text("情景对话中被外教纠偏的语法习惯与中式直译会自动归类到这里。")
                    .font(.caption)
                    .foregroundStyle(DS.Surface.inkSecondary)
            } else {
                ForEach(store.memory.grammarBlindspots) { spot in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            DSBadge(text: spot.pattern, style: .accent(.amber))
                            if spot.occurrences > 1 {
                                Text("出现 \(spot.occurrences) 次")
                                    .font(.caption2)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                            Spacer()
                            iconTouchButton("trash", accessibilityLabel: String(localized: "移除盲区 \(spot.pattern)")) {
                                store.removeGrammarBlindspot(id: spot.id)
                            }
                        }
                        Text("原句：\(spot.userExample)")
                            .font(.caption)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        Text("地道：\(spot.nativeFix)")
                            .font(.system(size: 14, weight: .semibold, design: .serif))
                            .foregroundStyle(DS.AccentTheme.teal.readableText)
                    }
                    .padding(10)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                }
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
    }
}
