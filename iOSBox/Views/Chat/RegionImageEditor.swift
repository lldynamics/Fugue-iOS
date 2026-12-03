import SwiftData
import SwiftUI

struct RegionImageEditor: View {
    let message: ChatMessage
    let attachmentID: UUID
    @Query private var providers: [ProviderConfig]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var containerWidth: CGFloat = 0
    @State private var selected: UUID?
    @State private var choice = ""
    @FocusState private var editingInstruction: Bool
    @State private var instruction = ""
    @State private var selection = CGRect.zero
    @State private var split = 0.5
    @State private var compare = false
    @State private var task: Task<Void, Never>?
    @State private var issue = ""
    @State private var share: ExportSharePayload?
    @State private var consent = AIConsentGate()
    @State private var activeImage: UIImage?
    @State private var parentImage: UIImage?

    private var theme: DS.AccentTheme { AppPreferences.shared.accentTheme }
    private var usesPadStudioLayout: Bool { horizontalSizeClass == .regular && containerWidth >= 680 }
    private var item: MessageAttachment? { message.attachments.first { $0.id == attachmentID } }
    private var versions: [EditedImage] { item?.editedVersions ?? [] }
    private var version: EditedImage? { versions.first { $0.id == selected } }
    private var eligibleProviders: [ProviderConfig] {
        providers.filter { $0.protocolType == .gemini || $0.protocolType == .openAIResponses }
    }
    private var hasValidSelection: Bool { selection.width >= 0.01 && selection.height >= 0.01 }
    private var isComparingVersion: Bool { compare && selected != nil }
    private var trimmedInstruction: String { instruction.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var imageLoadKey: String {
        "\(selected?.uuidString ?? "orig")|\(versions.count)|\(compare)"
    }

    private func picture(_ id: UUID?) -> UIImage? {
        let bytes: Data?
        if let id { bytes = versions.first(where: { $0.id == id })?.hydratedPNG(from: .shared) }
        else { bytes = item?.hydratedData(from: .shared, maximumBytes: MessageAttachment.maximumEncodedImageBytes) }
        guard let data = bytes, MessageAttachment.boundedImageSource(data: data) != nil else { return nil }
        return UIImage(data: data)
    }

    private func reloadCachedImages() async {
        let currentItem = item
        let currentVersions = versions
        let selectedID = selected
        let parentID = version?.parent
        let needsParent = isComparingVersion
        let (decodedActive, decodedParent) = await Task.detached(priority: .userInitiated) {
            func decode(_ id: UUID?) -> UIImage? {
                let bytes: Data?
                if let id {
                    bytes = currentVersions.first(where: { $0.id == id })?.hydratedPNG(from: .shared)
                } else {
                    bytes = currentItem?.hydratedData(from: .shared, maximumBytes: MessageAttachment.maximumEncodedImageBytes)
                }
                guard let data = bytes, MessageAttachment.boundedImageSource(data: data) != nil else { return nil }
                return UIImage(data: data)
            }
            return (decode(selectedID), needsParent ? decode(parentID) : nil)
        }.value
        guard !Task.isCancelled else { return }
        activeImage = decodedActive
        parentImage = decodedParent
    }

    var body: some View {
        Group {
            if usesPadStudioLayout {
                padStudioLayout
            } else {
                compactFormLayout
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        .navigationTitle("选区改图与版本对照")
        .navigationBarTitleDisplayMode(usesPadStudioLayout ? .inline : .automatic)
        .presentationSizing(.page)
        .aiConsentSheet(consent)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
                    .accessibilityIdentifier("regionEditor.close")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if editingInstruction {
                    Button("完成") { editingInstruction = false }
                        .accessibilityIdentifier("regionEditor.dismissKeyboard")
                }
            }
        }
        .onChange(of: selected) {
            selection = .zero
            if selected == nil { compare = false }
        }
        .sheet(item: $share) { payload in
            ReplyActivityShareSheet(items: [payload.url])
        }
        .task(id: imageLoadKey) {
            await reloadCachedImages()
        }
        .onDisappear { task?.cancel() }
    }

    private var padStudioLayout: some View {
        HStack(spacing: 0) {
            studioCanvasPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Surface.grouped)

            Rectangle()
                .fill(DS.Surface.hairline)
                .frame(width: 1)

            studioInspectorColumn
                .frame(width: 340)
                .background(DS.Surface.canvas)
        }
    }

    private var studioCanvasPane: some View {
        VStack(spacing: DS.Spacing.md) {
            if let image = activeImage {
                HStack(spacing: DS.Spacing.sm) {
                    DSBadge(
                        text: canvasDimensionSummary(for: image),
                        icon: isComparingVersion
                            ? "slider.horizontal.below.rectangle"
                            : (hasValidSelection ? "selection.pin.in.out" : "photo"),
                        style: hasValidSelection && !isComparingVersion ? .accent(theme) : .neutral
                    )

                    Spacer(minLength: DS.Spacing.sm)

                    Button {
                        selection = .zero
                    } label: {
                        Label("重置选区", systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(DS.Surface.card, in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .opacity((task != nil || isComparingVersion || !hasValidSelection) ? 0.42 : 1)
                    .disabled(task != nil || isComparingVersion || !hasValidSelection)

                    Button {
                        exportCurrentVersion()
                    } label: {
                        Label("导出当前版本", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(DS.Surface.card, in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }

                Spacer(minLength: 0)

                interactiveImageStage(image: image)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .strokeBorder(DS.Surface.strongBorder, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.10), radius: 12, x: 0, y: 4)
                    .padding(.horizontal, DS.Spacing.sm)

                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                Image(systemName: "photo")
                    .font(.largeTitle)
                    .foregroundStyle(DS.Surface.inkSecondary)
                Spacer(minLength: 0)
            }

            Text(isComparingVersion ? "滑动分隔线对照两个版本" : "在图上拖出需要修改的矩形")
                .font(.footnote)
                .foregroundStyle(DS.Surface.inkSecondary)
        }
        .padding(DS.Spacing.lg)
    }

    private var studioInspectorColumn: some View {
        let eligible = eligibleProviders
        return Form {
            Section {
                versionPicker
                if selected != nil {
                    Toggle("与编辑前对照", isOn: $compare)
                }
            }

            Section {
                TaskModelPicker(providers: eligible, choice: $choice, title: "图片编辑模型")
                TextField("描述选区内的修改", text: $instruction, axis: .vertical)
                    .lineLimit(3...7)
                    .focused($editingInstruction)
            }

            Section {
                sendAndStatusControls(eligible: eligible)
            }
        }
        .scrollContentBackground(.hidden)
        .background(DS.Surface.canvas)
    }

    private var compactFormLayout: some View {
        let eligible = eligibleProviders
        return Form {
            Section {
                versionPicker
                if selected != nil {
                    Toggle("与编辑前对照", isOn: $compare)
                }
                if let image = activeImage {
                    interactiveImageStage(image: image)
                }
                if hasValidSelection && !isComparingVersion {
                    Button("重置选区") { selection = .zero }
                        .disabled(task != nil)
                }
                Button("导出当前版本") {
                    exportCurrentVersion()
                }
                Text(isComparingVersion ? "滑动分隔线对照两个版本" : "在图上拖出需要修改的矩形")
                    .font(.footnote)
            }
            TaskModelPicker(providers: eligible, choice: $choice, title: "图片编辑模型")
            TextField("描述选区内的修改", text: $instruction, axis: .vertical)
                .lineLimit(1...4)
                .focused($editingInstruction)
            sendAndStatusControls(eligible: eligible)
        }
    }

    private var versionPicker: some View {
        Picker("版本", selection: $selected) {
            Text("原图").tag(nil as UUID?)
            ForEach(Array(versions.enumerated()), id: \.element.id) { i, v in
                Text("\(i + 1) · \(v.instruction)").tag(Optional(v.id))
            }
        }
        .disabled(task != nil)
    }

    @ViewBuilder
    private func sendAndStatusControls(eligible: [ProviderConfig]) -> some View {
        if isComparingVersion {
            Button("结束对照以继续选区") {
                compare = false
            }
            .buttonStyle(.bordered)
        }
        if let model = TaskModel.options(eligible).first(where: { $0.id == choice }) {
            Button("发送选区给 \(model.recipient)") {
                triggerEdit(with: model)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("regionEditor.send")
            .disabled(task != nil || compare || !hasValidSelection || trimmedInstruction.isEmpty)
        } else {
            Text("请选择支持图片编辑的 Gemini 模型或支持图像生成工具的 Responses 模型。")
        }
        if task != nil {
            HStack(spacing: DS.Spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Button("取消") { task?.cancel() }
            }
        }
        if !issue.isEmpty {
            Text(issue)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func interactiveImageStage(image: UIImage) -> some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .leading) {
                Image(uiImage: image)
                    .resizable()
                if isComparingVersion, let parent = parentImage {
                    Image(uiImage: parent)
                        .resizable()
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: size.width * split)
                        }
                    Rectangle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 0)
                        .frame(width: 2)
                        .offset(x: size.width * split - 1)
                        .allowsHitTesting(false)
                    Circle()
                        .fill(.white)
                        .frame(width: 24, height: 24)
                        .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 2)
                        .overlay {
                            Image(systemName: "arrow.left.and.right")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.black.opacity(0.75))
                        }
                        .position(x: size.width * split, y: size.height * 0.5)
                        .allowsHitTesting(false)
                } else if hasValidSelection {
                    let rectW = size.width * selection.width
                    let rectH = size.height * selection.height
                    let midX = size.width * selection.midX
                    let midY = size.height * selection.midY
                    Rectangle()
                        .fill(Color.yellow.opacity(0.10))
                        .frame(width: rectW, height: rectH)
                        .position(x: midX, y: midY)
                        .allowsHitTesting(false)
                    Rectangle()
                        .stroke(.yellow, lineWidth: 2)
                        .shadow(color: .black.opacity(0.35), radius: 1.5, x: 0, y: 0)
                        .frame(width: rectW, height: rectH)
                        .position(x: midX, y: midY)
                        .allowsHitTesting(false)
                    ForEach(0..<4, id: \.self) { corner in
                        let x = (corner % 2 == 0 ? selection.minX : selection.maxX) * size.width
                        let y = (corner < 2 ? selection.minY : selection.maxY) * size.height
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(.yellow)
                            .frame(width: 9, height: 9)
                            .overlay(
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .strokeBorder(.black.opacity(0.35), lineWidth: 1)
                            )
                            .position(x: x, y: y)
                            .allowsHitTesting(false)
                    }
                }
                RegionGestureSurface(
                    comparing: isComparingVersion,
                    value: isComparingVersion
                        ? split.formatted(.percent)
                        : (selection.isEmpty ? "" : Double(selection.width).formatted(.percent))
                ) { a, b in
                    guard task == nil else { return }
                    if isComparingVersion {
                        split = min(1, max(0, b.x))
                    } else {
                        let next = CGRect(
                            x: min(a.x, b.x),
                            y: min(a.y, b.y),
                            width: abs(a.x - b.x),
                            height: abs(a.y - b.y)
                        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                        if next.width >= 0.01, next.height >= 0.01 { selection = next }
                    }
                }
            }
        }
        .aspectRatio(image.size, contentMode: .fit)
    }

    private func canvasDimensionSummary(for image: UIImage) -> String {
        if isComparingVersion {
            return split.formatted(.percent)
        }
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        if hasValidSelection {
            let rect = CGRect(
                x: selection.minX * pixelSize.width,
                y: selection.minY * pixelSize.height,
                width: selection.width * pixelSize.width,
                height: selection.height * pixelSize.height
            ).integral.intersection(CGRect(origin: .zero, size: pixelSize))
            if !rect.isNull, !rect.isEmpty {
                return "\(Int(rect.width)) × \(Int(rect.height)) px"
            }
        }
        return "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px"
    }

    private func exportCurrentVersion() {
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Fugue-" + UUID().uuidString + ".png")
            guard let image = picture(selected), let data = image.pngData() else { throw LLMError.emptyResponse }
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            share = ExportSharePayload(url: url)
        } catch {
            issue = error.localizedDescription
        }
    }

    private func triggerEdit(with model: TaskModel) {
        consent.perform(recipients: [model.recipient]) {
            task = Task {
                defer { task = nil }
                do {
                    try await edit(model)
                    issue = ""
                } catch {
                    issue = error.localizedDescription
                }
            }
        }
    }

    static func replacingRegion(in base: UIImage, size: CGSize, rect: CGRect, with edit: UIImage) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            base.draw(in: CGRect(origin: .zero, size: size))
            edit.draw(in: rect)
        }
    }

    private func edit(_ model: TaskModel) async throws {
        guard let base = activeImage ?? picture(selected) else { throw LLMError.emptyResponse }
        let prompt = trimmedInstruction
        let id = try await Self.edit(model, message: message, attachmentID: attachmentID, base: base,
                                     parent: selected, selection: selection, prompt: prompt, context: context)
        instruction = ""
        selected = id
        compare = true
    }

    static func edit(_ model: TaskModel, message: ChatMessage, attachmentID: UUID, base: UIImage,
                     parent: UUID?, selection: CGRect, prompt: String, context: ModelContext) async throws -> UUID {
        guard let cg = base.cgImage, max(cg.width,cg.height) <= 4096,
              let attachment = message.attachments.first(where: { $0.id == attachmentID }),
              (attachment.editedVersions?.count ?? 0) < 12 else { throw ModelTaskError.invalid(String(localized: "支持最长边 4096 像素、最多 12 个版本")) }
        let size = CGSize(width: base.size.width * base.scale, height: base.size.height * base.scale)
        let rect = CGRect(x: selection.minX*size.width, y: selection.minY*size.height, width: selection.width*size.width, height: selection.height*size.height).integral.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isNull, !rect.isEmpty else { throw ModelTaskError.invalid(String(localized: "请先在图片上选择编辑区域")) }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let region = UIGraphicsImageRenderer(size: rect.size, format: format).pngData { _ in
            base.draw(in: CGRect(origin: CGPoint(x: -rect.minX, y: -rect.minY), size: size))
        }
        let input = MessageAttachment(kind: .image, fileName: "region.png", mimeType: "image/png", dataBase64: region.base64EncodedString(), extractedText: nil, byteSize: region.count)
        let out = try await model.run("", input: prompt, attachments: [input], image: true, limit: 8192)
        guard let encoded = out.images.first?.dataBase64, let bytes = Data(base64Encoded: encoded),
              MessageAttachment.boundedImageSource(data: bytes) != nil, let edit = UIImage(data: bytes) else { throw ModelTaskError.invalid(String(localized: "模型未返回编辑后的图片")) }
        let png = Self.replacingRegion(in: base, size: size, rect: rect, with: edit)
        try Task.checkCancellation()
        guard !message.isDeleted, let i = message.attachments.firstIndex(where: { $0.id == attachmentID }) else { throw LLMError.unavailableModel }
        var all = message.attachments
        let old = all
        var history = all[i].editedVersions ?? []
        guard history.count < 12, history.reduce(png.count, { $0 + $1.png.count }) <= 32*1024*1024 else { throw ModelTaskError.invalid(String(localized: "图片版本已达到存储上限")) }
        let result = EditedImage(parent: parent, instruction: prompt, png: png)
        let previousDate = message.conversation?.updatedAt
        history.append(result); all[i].editedVersions = history; message.attachments = all
        message.conversation?.updatedAt = Date()
        do { try context.save() } catch {
            message.attachments = old
            if let previousDate { message.conversation?.updatedAt = previousDate }
            throw error
        }
        return result.id
    }
}

/// Give a drag that starts inside the image precedence over the enclosing form's scroll gesture.
private struct RegionGestureSurface: UIViewRepresentable {
    let comparing: Bool
    let value: String
    let drag: (CGPoint, CGPoint) -> Void

    final class Surface: UIView {
        var drag: ((CGPoint, CGPoint) -> Void)?
        lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned))

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView { scroll.panGestureRecognizer.require(toFail: pan) }
                ancestor = view.superview
            }
        }

        @objc private func panned() {
            guard bounds.width > 0, bounds.height > 0, [.began, .changed, .ended].contains(pan.state) else { return }
            let end = pan.location(in: self)
            let offset = pan.translation(in: self)
            let a = CGPoint(x: (end.x - offset.x) / bounds.width, y: (end.y - offset.y) / bounds.height)
            let b = CGPoint(x: end.x / bounds.width, y: end.y / bounds.height)
            drag?(a, b)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(view.pan)
        view.isAccessibilityElement = true
        view.accessibilityTraits = .image
        view.accessibilityIdentifier = "regionEditor.canvas"
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.drag = drag
        view.accessibilityLabel = comparing ? String(localized: "版本对照") : String(localized: "图片选区")
        view.accessibilityValue = value
    }
}
