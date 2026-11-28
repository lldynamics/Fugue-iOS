import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

extension ComposerBarView {
    // MARK: - Expandable Capability & Attachment Drawer

    var capabilityDrawer: some View {
        let kbCount = conversation.assistanceSettings.knowledgeVolumeIDs.count
        let toolsOn = conversation.assistanceSettings.enableAgentTools

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Text("添加内容")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: DS.Spacing.sm) {
                    drawerTile(title: String(localized: "相册"), systemImage: "photo.on.rectangle") {
                        isCapabilityDrawerOpen = false
                        showPhotoPicker = true
                    }
                    .disabled(!draft.isLoaded || draft.processingAttachments > 0)

                    drawerTile(title: String(localized: "拍照"), systemImage: "camera") {
                        isCapabilityDrawerOpen = false
                        showCameraPicker = true
                    }
                    .disabled(!draft.isLoaded || draft.processingAttachments > 0)

                    drawerTile(title: String(localized: "扫描文档"), systemImage: "doc.viewfinder") {
                        isCapabilityDrawerOpen = false
                        if DocumentScannerView.isSupported {
                            showDocumentScanner = true
                        } else {
                            draft.attachmentError = String(localized: "当前设备不支持文档相机扫描，可通过「相册」或「拍照」导入图片后点击本地 OCR 转文字。")
                        }
                    }
                    .disabled(!draft.isLoaded || draft.processingAttachments > 0)

                    drawerTile(title: String(localized: "文件"), systemImage: "doc.badge.plus") {
                        isCapabilityDrawerOpen = false
                        showFileImporter = true
                    }
                    .disabled(!draft.isLoaded || draft.processingAttachments > 0)
                }
            }

            Divider().opacity(0.45)

            Text("对话与发送设置")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: DS.Spacing.sm) {
                    Menu {
                        webModeButton("关闭搜索", mode: .off)
                        webModeButton("搜索", mode: .search)
                    } label: {
                        drawerPillLabel(title: webModeTitle, systemImage: "globe", isActive: webMode != .off)
                    }
                    .accessibilityIdentifier("chatComposer.webMode")
                    .disabled(isGenerating)

                    if !preferences.simpleDailyMode && canShowThinkingControl {
                        Menu {
                            thinkingMenuItems
                        } label: {
                            drawerPillLabel(
                                title: conversation.enableThinking ? String(localized: "思考 · \(max(1, conversation.thinkingBudgetTokens / 1024))K") : String(localized: "思考"),
                                systemImage: "brain",
                                isActive: conversation.enableThinking
                            )
                        }
                        .accessibilityIdentifier("chatComposer.thinkingMenu")
                        .disabled(isGenerating)
                    }

                    drawerTogglePill(
                        title: String(localized: "开始新话题"),
                        systemImage: "scissors",
                        isActive: false
                    ) {
                        isCapabilityDrawerOpen = false
                        onInsertContextDivider()
                    }
                    .disabled(isGenerating)
                    .accessibilityHint("保留历史消息，后续请求不再携带分割线之前的上下文。")

                    if !preferences.simpleDailyMode {
                        if !conversation.isArenaMode && !conversation.isGroupMode {
                            drawerTogglePill(
                                title: String(localized: "工具"),
                                systemImage: "wrench.and.screwdriver",
                                isActive: toolsOn
                            ) {
                                preferences.triggerSelectionHaptic()
                                conversation.assistanceSettings.enableAgentTools.toggle()
                            }
                            .disabled(isGenerating)
                        }

                        if conversation.activeBookFriend == nil {
                            drawerTogglePill(
                                title: kbCount > 0 ? String(localized: "知识库 · \(kbCount)") : String(localized: "知识库"),
                                systemImage: kbCount > 0 ? "books.vertical.fill" : "books.vertical",
                                isActive: kbCount > 0
                            ) {
                                preferences.triggerSelectionHaptic()
                                isCapabilityDrawerOpen = false
                                onManageKnowledge()
                            }
                            .disabled(isGenerating)
                        }

                        drawerTogglePill(
                            title: String(localized: "发送选项"),
                            systemImage: "slider.horizontal.3",
                            isActive: false
                        ) {
                            isCapabilityDrawerOpen = false
                            onOpenOptions()
                        }
                        .disabled(isGenerating)
                    }
                }
            }
            .accessibilityIdentifier("composer.tools.settings")
            Text("联网搜索仅本次；原生联网、思考与工具用于本会话。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("新话题保留历史，后续请求不携带分割线前的上下文。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .dsCard(cornerRadius: DS.Radius.xl, fill: DS.Surface.card, borderColor: DS.Surface.strongBorder, padding: DS.Spacing.md)
        .shadow(color: Color.black.opacity(0.10), radius: 14, x: 0, y: 4)
        .padding(.horizontal, DS.Spacing.md)
    }
    var pendingAttachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(draft.attachments) { item in pendingAttachmentChip(item) }
            }
        }
    }

    /// One card: model, session chips and context use share a single header row; a quote sits right above
    /// the text it is quoted for. Keeps the conversation visible above the keyboard.
    var attachmentButton: some View {
        Button {
            preferences.triggerSelectionHaptic()
            withAnimation(.snappy(duration: 0.22)) {
                isCapabilityDrawerOpen.toggle()
            }
        } label: {
            Image(systemName: isCapabilityDrawerOpen ? "xmark" : "plus")
                .font(.title3.weight(.medium))
                .foregroundStyle(isCapabilityDrawerOpen ? Color.secondary : Color.primary)
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCapabilityDrawerOpen ? String(localized: "收起工具面板") : String(localized: "添加附件与能力"))
        .accessibilityHint("展开相册、相机、文件与联网思考等发送增强选项")
    }
    func removableChip(title: String, systemImage: String, tint: Color, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.75)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, 4)
            .background(theme.softFill, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    func drawerTile(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: DS.Spacing.xxs) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .multilineTextAlignment(.center)
            }
            .frame(width: typeSize.isAccessibilitySize ? 105 : 68)
            .frame(minHeight: typeSize.isAccessibilitySize ? 66 : 52)
            .background(DS.Surface.canvas, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    func drawerTogglePill(title: String, systemImage: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            drawerPillLabel(title: title, systemImage: systemImage, isActive: isActive)
        }
        .buttonStyle(.plain)
    }

    func drawerPillLabel(title: String, systemImage: String, isActive: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? theme.readableText : .primary)
        .padding(.horizontal, 11)
        .frame(minHeight: DS.TouchTarget.minimum)
        .background(isActive ? theme.softFill : DS.Surface.canvas, in: Capsule())
        .overlay(
            Capsule().strokeBorder(isActive ? theme.tintColor.opacity(0.4) : DS.Surface.hairline, lineWidth: 1)
        )
    }
    func appendAttachment(_ attachment: MessageAttachment) { draft.append(attachment) }

    @ViewBuilder
    func pendingAttachmentChip(_ item: MessageAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                attachmentReview = DraftAttachmentReview(sources: [item], recognize: false)
            } label: {
                if let uiImg = item.cachedImage {
                    Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                } else {
                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: item.mimeType == "application/pdf" ? "doc.richtext.fill" : "doc.text.fill")
                            .foregroundStyle(theme.readableText)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.fileName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                            Text(item.formattedSize)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 48)
                    .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("预览附件 \(item.fileName)")

            Button {
                draft.attachments.removeAll { $0.id == item.id }
                draft.save()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.68))
            }
            .offset(x: 5, y: -5)
            .accessibilityLabel("移除附件 \(item.fileName)")
        }
        .padding(.top, 5)
        .padding(.trailing, 5)
    }
}
