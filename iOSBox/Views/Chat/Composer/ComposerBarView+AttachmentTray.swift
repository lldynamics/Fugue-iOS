import SwiftData
import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import FugueCore

extension ComposerBarView {
    // MARK: - Expandable Capability & Attachment Drawer

    var capabilityDrawerBody: some View {
        let kbCount = conversation.assistanceSettings.knowledgeVolumeIDs.count
        let toolsOn = conversation.assistanceSettings.enableAgentTools

        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack {
                Text("添加内容")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if usesPhoneSingleComposer || !writingFirst { expandButton }
                Button { presentComposerTool(.materials) } label: {
                    Label("关联资料", systemImage: "books.vertical")
                        .font(.callout).frame(minHeight: DS.TouchTarget.minimum)
                }
                .accessibilityIdentifier("chatComposer.materials")
                if usesCapabilityPopover {
                    Button {
                        isCapabilityDrawerOpen = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("收起工具面板")
                }
            }
            // Equal-width tiles when they fit; scroll only when they don't (large text, extra tiles).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DS.Spacing.sm) { attachmentTiles }
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: DS.Spacing.sm) { attachmentTiles }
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
                        webModeButton("读取网址 · Tavily", mode: .readPage)
                    } label: {
                        drawerPillLabel(title: webModeTitle, systemImage: "globe", isActive: webMode != .off)
                    }
                    .hoverEffect(.highlight)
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
                        .hoverEffect(.highlight)
                        .accessibilityIdentifier("chatComposer.thinkingMenu")
                        .disabled(isGenerating)
                    }

                    if !preferences.simpleDailyMode {
                        drawerTogglePill(
                            title: String(localized: "工具"),
                            systemImage: "wrench.and.screwdriver",
                            isActive: toolsOn
                        ) {
                            preferences.triggerSelectionHaptic()
                            conversation.assistanceSettings.enableAgentTools.toggle()
                        }
                        .disabled(isGenerating)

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

            Divider().opacity(0.45)

            // An action, not a setting: kept apart from the toggles above.
            Button {
                isCapabilityDrawerOpen = false
                onInsertContextDivider()
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "scissors")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.readableText)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("开始新话题").font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                        Text("新话题保留历史，后续请求不携带分割线前的上下文。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isGenerating)
            .accessibilityLabel("开始新话题")
            .accessibilityHint("保留历史消息，后续请求不再携带分割线之前的上下文。")
        }
    }

    @ViewBuilder
    private var attachmentTiles: some View {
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

                    if !usesPhoneWorkspace || UIPasteboard.general.hasImages {
                        drawerTile(title: String(localized: "粘贴图片"), systemImage: "doc.on.clipboard") {
                            isCapabilityDrawerOpen = false
                            pasteImagesFromClipboard()
                        }
                        .disabled(!draft.isLoaded || draft.processingAttachments > 0)
                    }
    }

    var capabilityDrawer: some View {
        capabilityDrawerBody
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
            DS.Motion.withAccessibleAnimation(.snappy(duration: 0.22)) {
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
        .hoverEffect(.highlight)
        .accessibilityLabel(isCapabilityDrawerOpen && !usesCapabilityPopover ? String(localized: "收起工具面板") : String(localized: "添加附件与能力"))
        .accessibilityHint("展开相册、相机、文件与联网思考等发送增强选项")
        .popover(
            isPresented: Binding(
                get: { usesCapabilityPopover && isCapabilityDrawerOpen },
                set: { if !$0 { isCapabilityDrawerOpen = false } }
            ),
            arrowEdge: .bottom
        ) {
            capabilityDrawerBody
                .padding(DS.Spacing.lg)
                .frame(width: 560)
                .background(DS.Surface.card)
                .presentationCompactAdaptation(.popover)
        }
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
                    .accessibilityHidden(true)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, 4)
            .background {
                Capsule()
                    .fill(DS.Surface.card)
                    .overlay(Capsule().fill(theme.softFill))
                    .overlay(Capsule().strokeBorder(theme.tintColor.opacity(0.28), lineWidth: 1))
            }
            .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint("关闭")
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
            .frame(minWidth: typeSize.isAccessibilitySize ? 105 : 68, maxWidth: .infinity)
            .frame(minHeight: typeSize.isAccessibilitySize ? 66 : 52)
            .background(DS.Surface.canvas, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                    .strokeBorder(DS.Surface.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    func drawerTogglePill(title: String, systemImage: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            drawerPillLabel(title: title, systemImage: systemImage, isActive: isActive)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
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
        let delivery = item.draftDeliveryLabel
        let detail = delivery + " · " + item.formattedSize
        // Removal must not overlap the preview target or obscure the file name.
        HStack(spacing: 0) {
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
                                .truncationMode(.middle)
                            let brief = item.deliveryLabel(compact: true)
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: detail).fixedSize()
                                Text(verbatim: delivery).fixedSize()
                                Text(verbatim: brief + " · " + item.formattedSize).fixedSize()
                                Text(verbatim: brief).minimumScaleFactor(0.75)
                            }
                            .lineLimit(1)
                            .font(.caption2)
                            .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    .padding(.leading, DS.Spacing.sm)
                    .padding(.vertical, DS.Spacing.xs)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 176, minHeight: 48, alignment: .leading)
                    .containerRelativeFrame(typeSize.isAccessibilitySize ? .horizontal : [], alignment: .leading) { width, _ in
                        // Keep the scaled remove button visible in the attachment scroller.
                        min(520, max(DS.TouchTarget.minimum, width - 64))
                    }
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("预览附件 \(item.fileName)")
            .accessibilityValue(Text(verbatim: detail))
            .accessibilityHint("点按可查看内容和发送方式")

            Button {
                draft.attachments.removeAll { $0.id == item.id }
                draft.save()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("移除附件 \(item.fileName)")
        }
        .background(DS.Surface.subtle, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
    }

    // MARK: - Clipboard Paste & Drag-and-Drop

    static let supportedDropTypes: [UTType] = [
        .json,
        .fileURL,
        .pdf,
        .image,
        .utf8PlainText,
        .plainText
    ]

    var dropHighlightOverlay: some View {
        let radius: CGFloat = usesPhoneWorkspace ? DS.Radius.xl : DS.Radius.island
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(theme.softFill)
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(theme.tintColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            )
            .padding(.horizontal, writingFirst ? 0 : DS.Spacing.md)
            .padding(.bottom, writingFirst ? 0 : DS.Spacing.xs)
            .allowsHitTesting(false)
    }

    func pasteImagesFromClipboard() {
        guard draft.isLoaded, !draft.isDeleted else { return }
        let remainingSlots = max(0, AttachmentProcessor.maximumAttachmentCount - draft.attachments.count)
        guard remainingSlots > 0 else { draft.attachmentError = AttachmentError.limit.localizedDescription; return }
        let providers = UIPasteboard.general.itemProviders.lazy.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        let limited = Array(providers.prefix(remainingSlots))
        guard !limited.isEmpty else {
            draft.attachmentError = String(localized: "剪贴板中暂无可粘贴的图片。")
            return
        }
        _ = handleDrop(providers: limited)
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard draft.isLoaded, !draft.isDeleted, !providers.isEmpty else { return false }
        var remainingSlots = max(0, AttachmentProcessor.maximumAttachmentCount - draft.attachments.count)
        var attachmentLoaders: [@MainActor () async -> Result<MessageAttachment, Error>] = []
        var textLoaders: [@MainActor () async -> String?] = []
        var crossWindowQuoteProviders: [NSItemProvider] = []
        var hitAttachmentLimit = false

        func enqueueAttachment(_ loader: @escaping @MainActor () async -> Result<MessageAttachment, Error>) {
            if remainingSlots > 0 {
                remainingSlots -= 1
                attachmentLoaders.append(loader)
            } else {
                hitAttachmentLimit = true
            }
        }

        for provider in providers.prefix(AttachmentProcessor.maximumAttachmentCount * 2) {
            if CrossWindowDragPayload.hasLocalPayload(from: provider) {
                crossWindowQuoteProviders.append(provider)
            } else if provider.hasItemConformingToTypeIdentifier(UTType.json.identifier),
                      !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                continue
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                enqueueAttachment(Self.makeFileDropLoader(provider))
            } else if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                enqueueAttachment(Self.makeFileRepresentationDropLoader(provider, typeIdentifier: UTType.pdf.identifier))
            } else if provider.canLoadObject(ofClass: UIImage.self)
                || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                enqueueAttachment(Self.makeImageDropLoader(provider))
            } else if provider.canLoadObject(ofClass: String.self)
                || provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      textLoaders.count < AttachmentProcessor.maximumAttachmentCount {
                textLoaders.append(Self.makeTextDropLoader(provider))
            }
        }

        if hitAttachmentLimit {
            draft.attachmentError = AttachmentError.limit.localizedDescription
        }
        guard !attachmentLoaders.isEmpty || !textLoaders.isEmpty || !crossWindowQuoteProviders.isEmpty else {
            return hitAttachmentLimit
        }

        if !crossWindowQuoteProviders.isEmpty {
            let targetDraft = draft
            Task { @MainActor in
                for provider in crossWindowQuoteProviders {
                    if let payload = await CrossWindowDragPayload.loadIfPresent(from: provider) {
                        guard targetDraft.isLoaded, !targetDraft.isDeleted else { return }
                        payload.apply(to: targetDraft)
                        preferences.triggerLightHaptic()
                        inputFocus.wrappedValue = true
                    }
                }
            }
        }

        if !attachmentLoaders.isEmpty {
            draft.processingAttachments += 1
        }

        Task { @MainActor in
            if !attachmentLoaders.isEmpty {
                defer { draft.processingAttachments -= 1 }
                for loader in attachmentLoaders {
                    switch await loader() {
                    case .success(let attachment):
                        appendAttachment(attachment)
                    case .failure(let error as AttachmentError):
                        draft.attachmentError = error.localizedDescription
                    case .failure(let error):
                        draft.attachmentError = String(localized: "读取文件失败：\(error.localizedDescription)")
                    }
                }
            }

            if !textLoaders.isEmpty {
                var snippets: [String] = []
                var remaining = max(0, AttachmentProcessor.maxTextCharacters - draft.text.count)
                for loader in textLoaders {
                    guard remaining > 2 else { break }
                    if let text = await loader()?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        let part = text.prefix(remaining - 2)
                        snippets.append(String(part))
                        remaining -= part.count + 2
                    }
                }
                if !snippets.isEmpty, draft.isLoaded, !draft.isDeleted {
                    let currentBudget = max(0, AttachmentProcessor.maxTextCharacters - draft.text.count - 1)
                    let combined = String(snippets.joined(separator: "\n\n").prefix(currentBudget))
                    guard !combined.isEmpty else { return }
                    speech.stopDictationIfActive()
                    if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draft.text = combined
                    } else if draft.text.hasSuffix("\n") || draft.text.hasSuffix(" ") {
                        draft.text += combined
                    } else {
                        draft.text += "\n" + combined
                    }
                    draft.scheduleAutosave()
                }
            }
        }
        return true
    }

    private static func makeFileDropLoader(
        _ provider: NSItemProvider
    ) -> @MainActor () async -> Result<MessageAttachment, Error> {
        let fallbackType = provider.registeredTypeIdentifiers.first { $0 != UTType.fileURL.identifier }
        return { @MainActor in
            let droppedURL: URL? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
                        continuation.resume(returning: url)
                    } else if let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) {
                        continuation.resume(returning: url)
                    } else if let text = item as? String,
                              let url = URL(string: text) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }

            if let url = droppedURL, url.isFileURL {
                do {
                    let attachment = try await Task.detached(priority: .userInitiated) {
                        try AttachmentProcessor.processFileURL(url)
                    }.value
                    return .success(attachment)
                } catch let attachmentError as AttachmentError {
                    return .failure(attachmentError)
                } catch {
                    if let fallbackType {
                        return await loadAttachmentViaFileRepresentation(provider, typeIdentifier: fallbackType)
                    }
                    return .failure(error)
                }
            }

            if let fallbackType {
                return await loadAttachmentViaFileRepresentation(provider, typeIdentifier: fallbackType)
            }
            return .failure(AttachmentError.unsupportedBinary)
        }
    }

    private static func makeFileRepresentationDropLoader(
        _ provider: NSItemProvider,
        typeIdentifier: String
    ) -> @MainActor () async -> Result<MessageAttachment, Error> {
        { @MainActor in
            await loadAttachmentViaFileRepresentation(provider, typeIdentifier: typeIdentifier)
        }
    }

    static func loadAttachmentViaFileRepresentation(
        _ provider: NSItemProvider,
        typeIdentifier: String,
        imageOnly: Bool = false
    ) async -> Result<MessageAttachment, Error> {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                if let error {
                    continuation.resume(returning: .failure(error))
                    return
                }
                guard let url, url.isFileURL else {
                    continuation.resume(returning: .failure(AttachmentError.unsupportedBinary))
                    return
                }
                do {
                    let attachment = try AttachmentProcessor.processFileURL(url, imageOnly: imageOnly)
                    continuation.resume(returning: .success(attachment))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }

    private static func makeImageDropLoader(
        _ provider: NSItemProvider
    ) -> @MainActor () async -> Result<MessageAttachment, Error> {
        let imageTypeID = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }

        return { @MainActor in
            if let imageTypeID {
                return await loadAttachmentViaFileRepresentation(provider, typeIdentifier: imageTypeID, imageOnly: true)
            }
            return .failure(AttachmentError.unreadableImage)
        }
    }

    private static func makeTextDropLoader(_ provider: NSItemProvider) -> @MainActor () async -> String? {
        let hasUTF8 = provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
        let hasPlain = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        return { @MainActor in
            let typeID = hasUTF8 ? UTType.utf8PlainText.identifier : (hasPlain ? UTType.plainText.identifier : nil)
            guard let typeID else { return nil }
            return try? await ShareInputLoader.loadPlainText(provider, type: typeID)
        }
    }
}

extension CrossWindowDragPayload {
    @MainActor
    func apply(to draft: ChatDraftState) {
        switch self {
        case .readingCitation(let citation):
            try? draft.addReadingCitation(citation)
        case .quotedReply(let text, _, let origin):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                draft.addReplyQuote(trimmed, origin: origin)
            }
        }
    }
}
