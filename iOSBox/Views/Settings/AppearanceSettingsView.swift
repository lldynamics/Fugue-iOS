import SwiftUI
import UIKit

enum AppLanguageSettings {
    static var systemSettingsURL: URL? {
        URL(string: UIApplication.openSettingsURLString)
    }

    static func currentDisplayName(
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let preferred = bundle.preferredLocalizations.first ?? bundle.developmentLocalization ?? "en"
        return displayName(for: preferred, in: locale)
    }

    static func displayName(for identifier: String, in locale: Locale = .current) -> String {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-")
        switch normalized.lowercased() {
        case "zh-hans":
            return "简体中文"
        case "zh-hant":
            return "繁體中文"
        case "ja":
            return "日本語"
        case "en-us":
            return "English (US)"
        case "en":
            return "English"
        default:
            return locale.localizedString(forIdentifier: normalized) ?? identifier
        }
    }
}

struct AppLanguageSettingsButton: View {
    @Environment(\.openURL) private var openURL
    var font: Font = .body

    var body: some View {
        Button {
            if let url = AppLanguageSettings.systemSettingsURL {
                openURL(url)
            }
        } label: {
            HStack(spacing: DS.Spacing.xs) {
                Label("应用语言", systemImage: "character.bubble")
                    .font(font)
                    .foregroundStyle(.primary)
                Spacer(minLength: DS.Spacing.sm)
                Text(verbatim: AppLanguageSettings.currentDisplayName())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "arrow.up.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.appLanguage")
        .accessibilityHint("打开系统设置切换应用语言")
    }
}

struct AppearanceSettingsView: View {
    @State private var preferences = AppPreferences.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var baseBodySize: CGFloat = 17

    var body: some View {
        Form {
            Section {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: DS.Spacing.xs),
                        count: dynamicTypeSize.isAccessibilitySize ? 3 : 6
                    ),
                    spacing: DS.Spacing.sm
                ) {
                    ForEach(DS.AccentTheme.allCases) { theme in
                        let selected = preferences.accentTheme == theme
                        Button {
                            preferences.accentTheme = theme
                            preferences.triggerSelectionHaptic()
                        } label: {
                            VStack(spacing: DS.Spacing.xs) {
                                ZStack {
                                    Circle()
                                        .fill(theme.swatchColor)
                                        .frame(width: 28, height: 28)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .padding(3)
                                .overlay(
                                    Circle()
                                        .strokeBorder(selected ? theme.readableText : Color.clear, lineWidth: 2)
                                )

                                Text(theme.displayName)
                                    .font(.caption2.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, DS.Spacing.xxs)
            } header: {
                Text("主题强调色（宣纸昼 / 夜航墨自适应）")
            }

            Section {
                if dynamicTypeSize.isAccessibilitySize {
                    messageStylePicker.pickerStyle(.inline)
                    fontScalePicker.pickerStyle(.inline)
                } else {
                    messageStylePicker.pickerStyle(.segmented)
                    fontScalePicker.pickerStyle(.segmented)
                }

                Toggle("长文与回复使用人文衬线体", isOn: $preferences.literarySerifBody)

                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    Text("排版预览")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        if preferences.chatMessageStyle == .editorial {
                            HStack(alignment: .top, spacing: DS.Spacing.sm) {
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(preferences.accentTheme.solidFill)
                                    .frame(width: 2.5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("提问")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Text("帮我总结这一段的核心结论")
                                        .font(DS.Typography.prose(
                                            size: baseBodySize * preferences.fontScale,
                                            serif: preferences.literarySerifBody,
                                            weight: .semibold
                                        ))
                                        .foregroundStyle(.primary)
                                }
                            }
                        } else {
                            HStack {
                                Spacer(minLength: 48)
                                Text("帮我总结这一段的核心结论")
                                    .font(.system(size: baseBodySize * preferences.fontScale))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, DS.Spacing.md)
                                    .padding(.vertical, DS.Spacing.sm)
                                    .background(
                                        preferences.accentTheme.softFill,
                                        in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                            .strokeBorder(preferences.accentTheme.tintColor.opacity(0.32), lineWidth: 1)
                                    )
                            }
                        }

                        Text("清晰、克制的纸墨排版能让长对话与复调推演更耐读。")
                            .font(DS.Typography.prose(
                                size: baseBodySize * preferences.fontScale,
                                serif: preferences.literarySerifBody
                            ))
                            .lineSpacing(5)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.canvas, padding: DS.Spacing.md)
                }
                .padding(.vertical, DS.Spacing.xxs)
            } header: {
                Text("阅读排版")
            }

            Section {
                AppLanguageSettingsButton()
            } header: {
                Text("语言")
            } footer: {
                Text("前往系统设置可为本应用单独指定界面语言，分享扩展、小组件与快捷指令会自动同步。")
            }

            WorkspacePresetPickerSection()

            Section {
                Toggle("极简日常模式（界面减法）", isOn: $preferences.simpleDailyMode)
            } header: {
                Text("界面模式")
            } footer: {
                Text("收起部分对话工具和用量快捷入口。仍可在设置中查看用量。")
            }

            Section {
                Toggle("语习私教", isOn: $preferences.moduleEnglishCoachEnabled)
                if !preferences.showsFriendsWorkspace { DisabledCoachJournalLink() }
                Toggle("书中好友与角色目录", isOn: $preferences.moduleBookFriendsEnabled)
                Toggle("侧栏用量快捷入口", isOn: $preferences.moduleUsageTabEnabled)
            } header: {
                Text("空间模块开关")
            } footer: {
                Text("可按个人使用习惯隐藏不常用的进阶模块，关闭仅隐藏入口，不会删除已保存的数据。")
            }

            Section {
                Toggle("代码块默认显示行号", isOn: $preferences.codeDefaultLineNumbers)
                Toggle("思考完成后自动折叠思考链", isOn: $preferences.autoCollapseReasoning)
                Toggle("操作与生成完成触感反馈", isOn: $preferences.hapticFeedbackEnabled)
                Toggle("外接键盘按回车直接发送（Shift+回车换行）", isOn: $preferences.hardwareKeyboardReturnToSend)
                Toggle("常规单聊跳过发送前确认", isOn: $preferences.skipRoutineSendReview)
                    .accessibilityIdentifier("appearance.skipRoutineSendReview")
            } header: {
                Text("消息与交互")
            } footer: {
                Text("思考流式输出期间会显示限高实时预览窗；开启自动折叠后，正文开始输出时会自动收起思考过程。开启「常规单聊跳过发送前确认」后，无外部联网、工具或预算告警的普通提问将直接发送，长按发送键仍可手动确认。")
            }

            Section {
                ImageUploadQualityPicker()
            } header: {
                Text("图片与附件")
            } footer: {
                Text("标准（1600px）可显著节省上传流量与视觉 Token 消耗；高清（2400px）适合密集小字与表格截图 OCR；原图（最高 4096px）尽可能保留原始像素细节。")
            }

            if !preferences.recentModelIDs.isEmpty {
                Section("快捷记录") {
                    Button(role: .destructive) {
                        preferences.recentModelIDs = []
                    } label: {
                        Label("清空最近使用的模型记录", systemImage: "trash")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.grouped)
        .accessibilityIdentifier("settings.appearance.form")
        .navigationTitle("阅读与交互偏好")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var messageStylePicker: some View {
        Picker("对话消息样式", selection: $preferences.chatMessageStyle) {
            ForEach(AppPreferences.ChatMessageStyle.allCases) { style in
                Text(style.label).tag(style)
            }
        }
    }

    private var fontScalePicker: some View {
        Picker("对话正文大小", selection: $preferences.fontScale) {
            ForEach(AppPreferences.FontScaleOption.allCases) { option in
                Text(option.label).tag(option.rawValue)
            }
        }
    }
}

struct ImageUploadQualityPicker: View {
    @State private var preferences = AppPreferences.shared

    var body: some View {
        Picker("图片上传画质", selection: $preferences.imageUploadQuality) {
            ForEach(ImageUploadQuality.allCases) { quality in
                Text(quality.label).tag(quality)
            }
        }
        .accessibilityIdentifier("appearance.imageUploadQuality")
    }
}
