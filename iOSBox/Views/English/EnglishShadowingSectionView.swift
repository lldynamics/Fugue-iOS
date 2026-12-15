import SwiftUI

/// Interactive word-level shadowing & pronunciation studio embedded in Today's Lesson.
struct EnglishShadowingSectionView: View {
    let drills: [EnglishShadowingDrill]
    let accent: EnglishAccentPreference
    let coachingDrillID: UUID?
    let onEvaluateDrill: (UUID, ShadowingEvaluationSummary) -> Void
    let onRequestAICoach: ((EnglishShadowingDrill) -> Void)?

    @State private var speechCoach = CoachSpeechRuntime.shared
    @State private var preferences = AppPreferences.shared
    @State private var recordingDrillID: UUID?
    @State private var isFinalizingRecording = false
    @State private var emptySpeechNotice: String?
    @State private var liveTranscript: String = ""
    @State private var liveSegments: [(word: String, confidence: Float)] = []
    @State private var manualPracticeDrill: EnglishShadowingDrill?
    @State private var manualSpokenDraft: String = ""

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack {
                Label("跟读文本对照", systemImage: "waveform.badge.mic")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("点单词可单独慢读")
                    .font(.caption2)
                    .foregroundStyle(DS.Surface.inkSecondary)
            }

            if let err = speechCoach.speechError ?? emptySpeechNotice {
                HStack(spacing: 8) {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(DS.StatusText.warning)
                    Spacer(minLength: 0)
                    Button {
                        speechCoach.speechError = nil
                        emptySpeechNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.StatusText.warning)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DS.StatusText.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            ForEach(Array(drills.enumerated()), id: \.element.id) { index, drill in
                drillCard(drill, number: index + 1)
            }
        }
        .onDisappear {
            if recordingDrillID != nil {
                speechCoach.stopRecording()
            }
            speechCoach.stopSpeaking()
            recordingDrillID = nil
        }
        .sheet(item: $manualPracticeDrill) { drill in
            NavigationStack {
                Form {
                    Section("目标原句") {
                        Text(drill.sentence)
                            .font(.body.weight(.semibold))
                    }
                    Section("输入或听写你读出的句子（便于无麦克风环境测试评分）") {
                        TextField("输入英文句子检验对齐评分…", text: $manualSpokenDraft, axis: .vertical)
                            .lineLimit(2...4)
                            .textInputAutocapitalization(.never)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(DS.Surface.grouped)
                .navigationTitle("检验跟读对齐")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { manualPracticeDrill = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("评分") {
                            let summary = ShadowingEvaluator.evaluate(
                                expectedSentence: drill.sentence,
                                spokenTranscript: manualSpokenDraft
                            )
                            onEvaluateDrill(drill.id, summary)
                            manualPracticeDrill = nil
                        }
                        .disabled(manualSpokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    @ViewBuilder
    private func drillCard(_ drill: EnglishShadowingDrill, number: Int) -> some View {
        let isRecordingThis = recordingDrillID == drill.id && (speechCoach.isCaptureActive || isFinalizingRecording)

        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Text("句 \(number)")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(theme.readableText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(theme.softFill, in: Capsule())

                if let best = drill.bestScore {
                    let displayScore = drill.lastScore ?? best
                    let badgeText = (drill.lastScore != nil && drill.lastScore != best)
                        ? String(localized: "本次 \(displayScore)% · 最佳 \(best)%")
                        : String(localized: "识别文本匹配度 \(best)%")
                    DSBadge(
                        text: badgeText,
                        icon: displayScore >= 85 ? "checkmark.seal.fill" : "arrow.clockwise",
                        style: displayScore >= 85 ? .accent(.teal) : .accent(.amber)
                    )
                }

                Spacer()

                Button {
                    speechCoach.stopRecording()
                    recordingDrillID = nil
                    manualSpokenDraft = drill.lastSpokenTranscript ?? ""
                    manualPracticeDrill = drill
                } label: {
                    Image(systemName: "keyboard")
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("模拟跟读评分")
            }

            // Interactive Word-by-Word Colored Display
            interactiveWordFlow(for: drill)

            Text(drill.translationZh)
                .font(.footnote)
                .foregroundStyle(DS.Surface.inkSecondary)

            if !drill.focusTip.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "ear")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.readableText)
                        .padding(.top, 2)
                    Text(drill.focusTip)
                        .font(.caption)
                        .foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            if isRecordingThis {
                HStack(spacing: 8) {
                    Circle()
                        .fill(theme.solidFill)
                        .frame(width: 8, height: 8)
                    Text(liveTranscript.isEmpty ? String(localized: "请朗读上方英文原句…") : liveTranscript)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(theme.softFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            } else if let tokens = drill.lastEvaluationTokens {
                let wrongPairs = tokens.compactMap { t -> String? in
                    guard t.state == .missed || t.state == .fuzzy else { return nil }
                    if let heard = t.heardWord, !heard.isEmpty {
                        return String(localized: "\(t.expectedWord) → 识别为“\(heard)”")
                    }
                    return t.state == .fuzzy
                        ? String(localized: "模糊：\(t.expectedWord)")
                        : String(localized: "未匹配：\(t.expectedWord)")
                }
                if !wrongPairs.isEmpty {
                    Text(wrongPairs.prefix(4).joined(separator: "  ·  "))
                        .font(.caption2)
                        .foregroundStyle(DS.AccentTheme.vermilion.readableText)
                }
            }

            if let feedback = drill.aiCoachFeedback, !feedback.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(theme.solidFill)
                        .frame(width: 2.5)
                    Text(feedback)
                        .font(DS.Typography.prose(.footnote, serif: preferences.literarySerifBody))
                        .foregroundStyle(.primary)
                        .lineSpacing(4)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            // Action Bar (wrapping layout prevents overflow on narrow iPhones, 44pt minimum touch targets)
            WrappingWordFlowLayout(spacing: DS.Spacing.xs, lineSpacing: DS.Spacing.xs) {
                drillActionChip { speakEnglish(drill.sentence, slow: false) } label: {
                    Label("常速", systemImage: "speaker.wave.2.fill")
                }

                drillActionChip { speakEnglish(drill.sentence, slow: true) } label: {
                    Label("慢读", systemImage: "tortoise.fill")
                }

                drillActionChip(font: .caption.weight(.bold), foreground: theme.solidForeground, fill: isRecordingThis ? Color.red : theme.solidFill, horizontalPadding: 14) {
                    toggleDrillRecording(drill)
                } label: {
                    Label(
                        isRecordingThis
                            ? (isFinalizingRecording ? String(localized: "评分中…") : String(localized: "完成评分"))
                            : String(localized: "跟读"),
                        systemImage: isRecordingThis ? "stop.fill" : "mic.fill"
                    )
                }
                .disabled(isFinalizingRecording)

                if drill.lastSpokenTranscript != nil, let onRequestAICoach {
                    drillActionChip(foreground: theme.readableText, fill: theme.softFill, horizontalPadding: 10) {
                        onRequestAICoach(drill)
                    } label: {
                        if coachingDrillID == drill.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("练习建议", systemImage: "sparkle")
                        }
                    }
                    .disabled(coachingDrillID != nil)
                }
            }
        }
        .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, borderColor: DS.Surface.hairline, padding: DS.Spacing.md)
    }

    @ViewBuilder
    private func interactiveWordFlow(for drill: EnglishShadowingDrill) -> some View {
        let tokens: [ShadowingWordResult] = drill.lastEvaluationTokens ?? drill.sentence
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .map { ShadowingWordResult(expectedWord: $0, state: .accurate, heardWord: nil) }
        let hasEvaluated = drill.lastEvaluationTokens != nil

        WrappingWordFlowLayout(spacing: 6, lineSpacing: 7) {
            ForEach(tokens) { item in
                let wordTheme = accentTheme(for: item.state)
                Button {
                    speakEnglish(item.expectedWord, slow: true)
                } label: {
                    Text(item.expectedWord)
                        .font(.system(.body, design: .serif, weight: .semibold))
                        .foregroundStyle(hasEvaluated ? wordTheme.readableText : .primary)
                        .padding(.horizontal, hasEvaluated ? 6 : 2)
                        .padding(.vertical, 2)
                        .background(hasEvaluated ? wordTheme.softFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func speakEnglish(_ text: String, slow: Bool) {
        preferences.triggerSelectionHaptic()
        speechCoach.speakEnglish(text, accent: accent, slow: slow)
    }

    private func drillActionChip<Label: View>(font: Font = .caption.weight(.semibold), foreground: Color = .primary,
                                            fill: Color = DS.Surface.subtle, horizontalPadding: CGFloat = 11,
                                            action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label().font(font).foregroundStyle(foreground).padding(.horizontal, horizontalPadding)
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum).background(fill, in: Capsule())
        }.buttonStyle(.plain)
    }

    private func accentTheme(for state: ShadowingWordState) -> DS.AccentTheme {
        switch state {
        case .accurate: .teal
        case .fuzzy: .amber
        case .missed: .vermilion
        }
    }

    private func finalizeCapturedDrill(_ drill: EnglishShadowingDrill, transcript: String, segments: [(word: String, confidence: Float)]) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            emptySpeechNotice = String(localized: "未检测到有效语音，请靠近麦克风重试。")
            return
        }
        emptySpeechNotice = nil
        let summary = ShadowingEvaluator.evaluate(
            expectedSentence: drill.sentence,
            spokenTranscript: trimmed,
            segmentConfidences: segments
        )
        onEvaluateDrill(drill.id, summary)
    }

    private func toggleDrillRecording(_ drill: EnglishShadowingDrill) {
        guard !isFinalizingRecording else { return }
        emptySpeechNotice = nil

        // Stop current drill gracefully (preserving final ASR confidence pass).
        if recordingDrillID == drill.id && speechCoach.isCaptureActive {
            isFinalizingRecording = true
            let targetDrill = drill
            Task { @MainActor in
                await speechCoach.stopRecordingGracefully()
                defer {
                    isFinalizingRecording = false
                    if recordingDrillID == targetDrill.id {
                        recordingDrillID = nil
                    }
                }
                // Only evaluate manually if the recognizer's `isFinal` callback hasn't already finished this drill.
                if recordingDrillID == targetDrill.id {
                    finalizeCapturedDrill(targetDrill, transcript: liveTranscript, segments: liveSegments)
                }
            }
            return
        }

        // Switching from another active drill: cleanly stop & evaluate previous drill before starting the new one.
        if let previousID = recordingDrillID, previousID != drill.id, speechCoach.isCaptureActive {
            let previousDrill = drills.first { $0.id == previousID }
            let previousTranscript = liveTranscript
            let previousSegments = liveSegments
            speechCoach.stopRecording()
            recordingDrillID = nil
            if let previousDrill, !previousTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalizeCapturedDrill(previousDrill, transcript: previousTranscript, segments: previousSegments)
            }
        } else if speechCoach.isCaptureActive {
            speechCoach.stopRecording()
        }

        liveTranscript = ""
        liveSegments = []
        recordingDrillID = drill.id
        preferences.triggerSelectionHaptic()
        let capturedDrillID = drill.id
        speechCoach.startEnglishRecording(accent: accent) { transcript, segments, isFinal in
            guard recordingDrillID == capturedDrillID else { return }
            liveTranscript = transcript
            liveSegments = segments
            if isFinal {
                recordingDrillID = nil
                finalizeCapturedDrill(drill, transcript: transcript, segments: segments)
            }
        }
    }
}

/// Lightweight custom `Layout` that wraps tappable word tokens across lines cleanly.
struct WrappingWordFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, offsets: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        var offsets: [CGPoint] = []
        offsets.reserveCapacity(subviews.count)
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth { x = 0; y += rowHeight + lineSpacing; rowHeight = 0 }
            offsets.append(CGPoint(x: x, y: y))
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return (CGSize(width: usedWidth, height: y + rowHeight), offsets)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, offset) in zip(subviews, arrange(maxWidth: bounds.width, subviews: subviews).offsets) {
            view.place(at: CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y), proposal: .unspecified)
        }
    }
}
