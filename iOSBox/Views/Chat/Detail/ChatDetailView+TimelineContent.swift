import SwiftData
import SwiftUI
import UIKit
import FugueCore

extension ChatDetailView {
    @ViewBuilder var practiceTimeline: some View {
        VStack(spacing: 0) {
            if let checkpoint = conversation.assistanceSettings.studyCheckpoint {
                StudyPracticeHeader(chat: conversation, checkpoint: checkpoint) {
                    let current = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !current.isEmpty { return current }
                    return PromptAssembler.eligiblePromptContext(activeMessages).last { $0.role == .user && !$0.content.isEmpty }?.content
                }
                Divider()
            }
            timelineAndComposer
        }
    }

    var timelineFooter: some View {
        VStack(spacing: 0) {
            ChatSpeechMiniPlayer(conversationID: conversation.id) { messageID in
                timelineReadingPosition.messageID = messageID
                isPinnedToBottom = false
                pendingScrollMessageID = messageID
            }
            if let clearedHistory { undoClearBar(clearedHistory) }
            if let pending = session.pendingApproval { webpageApprovalBar(pending) }
            if conversation.isGroupMode {
                Text(String(localized: "历史圆桌只供查看。可从右上角菜单分享与导出。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.sm)
                    .accessibilityLabel("圆桌沙龙")
                    .accessibilityValue("历史圆桌只供查看。可从右上角菜单分享与导出。")
                    .accessibilityIdentifier("chat.archivedRoundtable")
            } else {
                composer(writingFirst: false)
            }
        }
    }
    func dismissUndoIfRestored() {
        guard let saved = clearedHistory, conversation.messages.count >= saved.messages.count else { return }
        let currentIDs = Set(conversation.messages.map(\.id))
        if saved.messages.allSatisfy({ currentIDs.contains($0.id) }) { clearedHistory = nil }
    }

    func undoClearBar(_ saved: ConversationBackup) -> some View {
        HStack {
            Text("已清空 \(saved.messages.count) 条消息").font(.footnote)
            Spacer()
            Button("撤销清空") {
                do {
                    try BackupService.undoClear(saved, in: modelContext)
                    clearedHistory = nil
                    SpotlightIndexService.shared.indexConversation(conversation)
                } catch { presentHistoryError(error.localizedDescription) }
            }
            .disabled(session.isGenerating)
            Button { clearedHistory = nil } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭")
        }
        .padding(.horizontal)
        .padding(.vertical, DS.Spacing.xs)
        .background(.ultraThinMaterial)
    }

    var missingKeyCard: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "key.fill")
                .foregroundStyle(DS.StatusText.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("尚未连接可用于本次对话的模型")
                    .font(.footnote.weight(.semibold))
                Text(canPickConnectedModel ? String(localized: "请选择用于本次对话的已启用模型。") : String(localized: "选择服务商并验证模型连接，完成后可以继续编辑这份草稿。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(canPickConnectedModel ? String(localized: "选择模型") : String(localized: "去配置")) { beginModelSetup() }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
        }
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.StatusText.warning.opacity(0.10), borderColor: DS.StatusText.warning.opacity(0.22), padding: DS.Spacing.md)
    }

    func partialUnreadyCard(_ warning: String) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.StatusText.warning)
            Text(warning)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if !conversation.isGroupMode {
                Button("调整") {
                    beginModelSetup()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .dsCard(cornerRadius: DS.Radius.md, fill: DS.StatusText.warning.opacity(0.08), borderColor: DS.StatusText.warning.opacity(0.20), padding: DS.Spacing.md)
    }

    var emptyWelcomeView: some View {
        let friend = conversation.activeBookFriend
        let compact = usesPhoneWorkspace && inputFocused && friend == nil && !conversation.isGroupMode
        return VStack(spacing: compact ? DS.Spacing.sm : DS.Spacing.lg) {
            if friend == nil && !conversation.isGroupMode && Conversation.isDefaultTitle(conversation.title) {
                FugueSealMark(character: "夜", size: compact ? 40 : 56, theme: theme)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                        .fill(theme.softFill)
                        .frame(width: 64, height: 64)
                    AssistantEmojiIcon(emoji: conversation.assistantEmoji, font: .system(size: 34))
                        .frame(width: 64, height: 64)
                }
                .accessibilityHidden(true)
            }

            VStack(spacing: DS.Spacing.xs) {
                Text(
                    friend?.byline ?? (conversation.isGroupMode
                        ? conversation.title
                        : String(localized: "今晚想推演什么问题？"))
                )
                .font(.system(.title3, design: preferences.literarySerifBody ? .serif : .default).weight(.bold))

                if !compact {
                    Text(
                        friend.map { String(localized: "和《\($0.bookTitle)》中的\($0.name)聊聊天。") }
                            ?? String(localized: "支持随时在底部切换不同服务商的模型接力回答，也可发送图片与 PDF 文档。")
                    )
                    .font(.footnote)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                }
            }

            if conversation.isGroupMode && !conversation.groupMembers.isEmpty {
                FlowGroupRosterPreview(members: conversation.groupMembers)
            }

            VStack(spacing: DS.Spacing.sm) {
                if friend != nil {
                    quickSuggestionButton(String(localized: "你好，可以讲讲你的故事吗？"))
                    quickSuggestionButton(String(localized: "遇到难以决定的事时，你会怎么做？"))
                } else {
                    let examples = welcomeExamples
                    ForEach(examples.prefix(compact ? 2 : examples.count), id: \.self) { example in
                        quickSuggestionButton(example)
                    }
                    if compact {
                        Button {
                            inputFocused = false
                        } label: {
                            Label("更多示例", systemImage: "chevron.down")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(theme.readableText)
                                .frame(minHeight: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("chat.welcome.more")
                    }
                }
            }
            .padding(.top, DS.Spacing.xxs)
        }
    }

    private var welcomeExamples: [String] {
        if preferences.simpleDailyMode {
            return [
                String(localized: "帮我把这段零散会议记录整理成结论与待办行动项（含明确日期）"),
                String(localized: "帮我针对这条工作消息起草正式、温和、简短 3 版纯文本回复"),
                String(localized: "把本周工作碎片记录提炼成重点突出、带量化结果的周报"),
                String(localized: "用大白话帮我审一下这份合同/账单里的费用、违约和避坑条款")
            ]
        }
        return [
            String(localized: "帮我把这段学习笔记整理成三个要点"),
            String(localized: "用通俗的话解释这段文字"),
            String(localized: "帮我润色这段文字，保留原意"),
            String(localized: "帮我制定一周学习计划")
        ]
    }

    func quickSuggestionButton(_ prompt: String) -> some View {
        Button {
            guard draft.isLoaded, !draft.isDeleted else { return }
            draft.text = draft.text.isEmpty ? prompt : draft.text + "\n" + prompt
            draft.flushForTransition()
            inputFocused = true
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "arrow.up.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
            .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

struct FlowGroupRosterPreview: View {
    let members: [GroupMember]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(members) { member in
                    HStack(spacing: DS.Spacing.xs) {
                        Text(member.avatarEmoji)
                            .font(.subheadline)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(member.displayLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(member.isMuted ? .secondary : .primary)
                            Text(member.target.modelDisplayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(Color(hex: member.accentHex).opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                            .strokeBorder(DS.Surface.hairline, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, DS.Spacing.lg)
        }
    }
}
