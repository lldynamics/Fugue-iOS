import FugueCore
import FugueLLM
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ReadingComposerView: View {
    @State var input: ReadingInput
    let models: [SharedModelEntry]
    let connection: (SharedModelEntry) throws -> SharedConnection
    let persist: (ExternalRunReceipt) throws -> Void
    let saveDraft: (SharedDraftEntry) throws -> Void
    let close: (UUID?) -> Void

    @Environment(\.openURL) private var openURL
    @State private var selection = ""
    @State private var confirmDiscard = false
    @State private var didInitialize = false
    @State private var consent = AIConsentGate()
    @State private var action: ReadingAction = .summarize
    @State private var language = Self.defaultTargetLanguage
    @State private var customQuestion = ""
    @State private var urlText = ""
    @State private var copiedResult = false
    @State private var error: String?
    @State private var session = ReadingSession()

    private static var defaultTargetLanguage: String {
        let code = (Locale.preferredLanguages.first ?? "zh-Hans").lowercased()
        if code.hasPrefix("zh-hant") || code.hasPrefix("zh-tw") || code.hasPrefix("zh-hk") {
            return String(localized: "繁体中文")
        }
        if code.hasPrefix("zh") {
            return String(localized: "简体中文")
        }
        if code.hasPrefix("ja") {
            return String(localized: "日语")
        }
        return String(localized: "英语")
    }

    private var hasPDF: Bool { input.attachments.contains { $0.mimeType == "application/pdf" } }

    private var hasOnlySourceLink: Bool {
        !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        input.attachments.isEmpty
    }

    static func safeMarkdown(_ raw: String) -> AttributedString {
        if var attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attributed.runs {
                guard let url = run.link else { continue }
                if !["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    attributed[run.range].link = nil
                }
            }
            return attributed
        }
        return AttributedString(raw)
    }

    private func formattedMarkdownText(_ raw: String) -> Text {
        Text(Self.safeMarkdown(raw))
    }

    var body: some View {
        NavigationStack {
            Form {
                if hasPDF {
                    Text("先将 PDF 原件存入本机草稿，可在「夜奔」中查看、提取文字并选择模型发送。")
                        .foregroundStyle(.secondary)
                } else if models.isEmpty {
                    Text("可以先存为本机草稿。要在这里直接发送，请在「夜奔」的服务商设置中启用系统分享。")
                        .foregroundStyle(.secondary)
                } else {
                    Section("处理方式") {
                        Picker("操作", selection: $action) {
                            ForEach(ReadingAction.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        if action == .translate { TextField("目标语言", text: $language) }
                        if action == .ask { TextField("输入你的指令或问题…", text: $customQuestion, axis: .vertical).lineLimit(1...4) }
                        Picker("模型", selection: $selection) {
                            ForEach(models) { model in
                                Text("\(model.target.modelDisplayName) · \(model.target.providerName)").tag(model.id)
                            }
                        }
                    }.disabled(session.isRunning || session.receipt != nil)
                }

                if session.receipt == nil {
                    Section {
                        TextField("https://example.com/article", text: $urlText)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    } header: { Text("网页链接（可选）") } footer: {
                        Text("保留浏览器分享的链接。夜奔不会自行下载网页；可分享已打开页面的正文或 PDF。")
                    }

                    Section("发送内容预览") {
                        if !input.attachments.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(input.attachments) { att in
                                        if let uiImg = att.cachedThumbnail(maxPixelSize: 216) {
                                            Image(uiImage: uiImg)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 72, height: 72)
                                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        } else if att.kind == .document {
                                            Label {
                                                VStack(alignment: .leading) {
                                                    Text(verbatim: att.fileName)
                                                    Text(verbatim: att.formattedSize).font(.caption)
                                                }
                                            } icon: { Image(systemName: "doc.richtext") }
                                        }
                                    }
                                }
                            }
                        }
                        if !input.title.isEmpty { Text(input.title).font(.headline) }
                        TextEditor(text: $input.text).frame(height: input.attachments.isEmpty ? 180 : 100)
                            .accessibilityLabel("发送内容预览")
                        Text("\(input.text.count) 个字符")
                            .font(.caption).foregroundStyle(.secondary)
                        if input.isTruncated || input.text.count > URLReader.maximumCharacters {
                            Text("内容较长，仅发送前 60000 个字符。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Section {
                        Button("存为草稿，稍后提问") {
                            do {
                                let draft = try SharedDraftEntry(input: input, link: urlText, question: customQuestion)
                                try saveDraft(draft)
                                close(draft.id)
                            } catch { self.error = error.localizedDescription }
                        }
                        .disabled((input.text.isEmpty && urlText.isEmpty && input.attachments.isEmpty && customQuestion.isEmpty))
                        .accessibilityIdentifier("share.saveDraft")
                        if !hasPDF {
                            Button("开始处理") { start() }
                                .disabled(models.isEmpty || (input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && input.attachments.isEmpty))
                            if hasOnlySourceLink {
                                Text("这里只收到了网址。可存为草稿，再在夜奔中选择联网读取。为保护隐私，草稿不会保留网址查询参数；也可以从浏览器分享正文或 PDF。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if URLComponents(string: urlText)?.percentEncodedQuery != nil {
                                    Text("这个网址带有参数。草稿不会把省略参数后的地址当成原网页自动读取；请分享正文或 PDF，或手动粘贴确认后的完整网址。")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    } footer: {
                        if !hasPDF && !models.isEmpty {
                            Text("预览中的内容将发送给所选服务商，可能产生 API 费用。结果与用量保存在「夜奔」；模型总结不等于事实核查。")
                        }
                    }
                }

                if let receipt = session.receipt {
                    Section("处理结果") {
                        if session.isRunning {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(receipt.answer.isEmpty && !receipt.reasoning.isEmpty
                                     ? String(localized: "正在深度思考…")
                                     : String(localized: "正在生成…"))
                            }
                        }
                        if !receipt.answer.isEmpty {
                            formattedMarkdownText(receipt.answer)
                                .textSelection(.enabled)
                        }
                        if let reason = receipt.finishReason.flatMap(LLMFinishReason.init(rawValue:)) {
                            Text(reason.userNotice).foregroundStyle(.orange)
                        }
                        if let error = receipt.error { Text(error).foregroundStyle(.orange) }
                        if session.isRunning { Button("停止生成", role: .destructive) { session.cancel() } }
                        else {
                            if !receipt.answer.isEmpty {
                                HStack(spacing: 16) {
                                    Button {
                                        #if canImport(UIKit)
                                        UIPasteboard.general.string = receipt.answer
                                        #endif
                                        copiedResult = true
                                    } label: {
                                        Label(
                                            copiedResult ? String(localized: "已复制") : String(localized: "复制结果"),
                                            systemImage: copiedResult ? "checkmark" : "doc.on.doc"
                                        )
                                    }
                                    .buttonStyle(.borderless)

                                    ShareLink(item: receipt.answer) {
                                        Label("分享结果", systemImage: "square.and.arrow.up")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            if let deepLink = URL(string: "iosbox://conversation/\(receipt.id.uuidString)") {
                                Button {
                                    openURL(deepLink) { _ in
                                        close(receipt.id)
                                    }
                                } label: {
                                    Label("在「夜奔」中继续对话", systemImage: "arrow.up.forward.app")
                                }
                            }
                            Text("关闭后可在「夜奔」的对话和用量中查看。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if let error = session.saveError {
                    Section {
                        Text(error).foregroundStyle(.red)
                        Button("重试保存") { session.retrySave() }
                        Button("放弃并关闭", role: .destructive) { confirmDiscard = true }
                    }
                }
            }
            .navigationTitle("分享与精读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(session.isRunning ? String(localized: "停止并关闭") : String(localized: "完成")) {
                        Task {
                            session.cancel()
                            await session.wait()
                            guard session.saveError == nil else { return }
                            close(session.receipt?.id)
                        }
                    }
                }
            }
            .confirmationDialog("放弃未保存的内容？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃并关闭", role: .destructive) {
                    session.cancel()
                    close(nil)
                }
                Button("取消", role: .cancel) {}
            }
            .aiConsentSheet(consent)
            .onAppear {
                guard !didInitialize else { return }
                didInitialize = true
                if !input.attachments.isEmpty {
                    selection = models.first(where: { $0.spec.supportsVision })?.id ?? models.first?.id ?? ""
                    action = .ask
                } else {
                    selection = models.first?.id ?? ""
                }
                urlText = input.url?.absoluteString ?? ""
            }
            .onDisappear { session.cancel() }
            .interactiveDismissDisabled(session.isRunning || session.saveError != nil)
        }
    }

    private func start() {
        guard !hasPDF, let model = models.first(where: { $0.id == selection }) else { return }
        if !input.attachments.isEmpty && !model.spec.supportsVision {
            error = String(localized: "所选模型未启用识图能力，请选择支持图片的模型。")
            return
        }
        do {
            let enteredURL = urlText
            let selectedAction = action
            let selectedLanguage = language
            let question = customQuestion
            var source = input
            source.url = ReadingInput.sharedSourceURL(enteredURL)
            let prompt = try source.prompt(action: selectedAction, language: selectedLanguage.isEmpty ? String(localized: "简体中文") : selectedLanguage, question: question)
            let display = source.displayPrompt(action: selectedAction, language: selectedLanguage, question: question)
            let fallbackTitle = source.text.isEmpty ? String(localized: "分析图片") : String(source.text.prefix(36))
            let title = selectedAction.title + " · " + (source.title.isEmpty ? fallbackTitle : source.title)
            let attachments = source.attachments
            let resolved = try connection(model)
            let recipient = AppCompliance.recipient(provider: model.target.providerName, model: model.target.modelDisplayName,
                                                     baseURL: resolved.baseURL)
            consent.perform(recipients: [recipient], isCurrent: {
                urlText == enteredURL && selection == model.id && (try? connection(model)) == resolved
            }) {
                send(model, prompt: prompt, attachments: attachments, title: title, display: display, expected: resolved)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func send(_ model: SharedModelEntry, prompt: String, attachments: [MessageAttachment],
                      title: String, display: String, expected: SharedConnection) {
        do {
            let current = try connection(model)
            guard current == expected else {
                throw LLMError.apiError(String(localized: "连接配置已更改，请重新验证。"))
            }
            var request = try current.request(for: model, text: prompt, systemPrompt: ReadingInput.systemPrompt, attachments: attachments)
            request.validateBeforeSending = {
                guard try connection(model) == expected else { throw AppCompliance.RequestChanged() }
            }
            session.start(entry: model, request: request, title: title, displayPrompt: display, persist: persist)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
