import AppIntents
import SwiftData
import UniformTypeIdentifiers
import FugueCore

struct SkillPresetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "AI 技能"
    static let defaultQuery = SkillPresetEntityQuery()

    var id: String
    var name: String
    var subtitle: String
    var systemPrompt: String
    var userPrefix: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)"
        )
    }

    static var builtInWorkflowSkills: [SkillPresetEntity] {
        [
            SkillPresetEntity(
                id: "workflow:json-extract",
                name: String(localized: "提取账单与结构化 JSON"),
                subtitle: String(localized: "从截图或文本提取金额、商户、日期与明细 JSON"),
                systemPrompt: "You extract structured fields accurately from receipts, bills, or messy text. Output clean JSON with keys: merchant, date, currency, amount, category, items, summary.",
                userPrefix: String(localized: "请提取以下内容或图片中的关键信息并输出标准 JSON：\n\n")
            ),
            SkillPresetEntity(
                id: "workflow:action-items",
                name: String(localized: "提炼行动项与日程清单"),
                subtitle: String(localized: "从会议记录或长文提取待办事项、负责人与截止时间"),
                systemPrompt: "You distill concrete action items, owners, deadlines, and key decisions concisely in Markdown bullet points.",
                userPrefix: String(localized: "请从以下内容中提炼核心结论、待办行动项与关键时间节点：\n\n")
            ),
            SkillPresetEntity(
                id: "workflow:summarize",
                name: String(localized: "核心要点精炼总结"),
                subtitle: String(localized: "先给一句话结论，再列核心论据与建议"),
                systemPrompt: "",
                userPrefix: String(localized: "请帮我提炼以下内容的核心要点、关键结论与行动建议：\n\n")
            ),
            SkillPresetEntity(
                id: "workflow:translate",
                name: String(localized: "地道中英互译"),
                subtitle: String(localized: "自动识别语种并输出母语级译文"),
                systemPrompt: "",
                userPrefix: String(localized: "请将以下内容翻译为地道自然的表达（中文译英文，外文译简体中文），保留格式与专有名词：\n\n")
            )
        ]
    }
}

struct SkillPresetEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SkillPresetEntity] {
        let allItems = SkillPresetEntity.builtInWorkflowSkills
        return allItems.filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [SkillPresetEntity] {
        let allItems = SkillPresetEntity.builtInWorkflowSkills
        return allItems.filter {
            ($0.name + " " + $0.subtitle).localizedCaseInsensitiveContains(string)
        }
    }

    func suggestedEntities() async throws -> [SkillPresetEntity] {
        SkillPresetEntity.builtInWorkflowSkills
    }

}

struct RunSkillIntent: AppIntent {
    static let title: LocalizedStringResource = "运行 AI 技能"
    static let description = IntentDescription("调用「夜奔」中的结构化技能（如提取账单 JSON、提炼待办、翻译总结），支持绑定操作按钮与快捷指令流水线。")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    #if compiler(>=6.2)
    @available(iOS 26.0, *) static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    #endif

    @Parameter(title: "AI 技能")
    var skill: SkillPresetEntity

    @Parameter(title: "输入文本（可选）", inputConnectionBehavior: .connectToPreviousIntentResult)
    var input: String?

    @Parameter(title: "图片（可选）", supportedContentTypes: [.image])
    var image: IntentFile?

    @Parameter(title: "指定模型（留空自动选就绪模型）")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("运行技能 \(\.$skill)") {
            \.$input
            \.$image
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let lock = try ShortcutService.lockAuthorization()
        guard SkillPresetEntity.builtInWorkflowSkills.contains(where: { $0.id == skill.id }) else { throw SystemEntryError.retiredSkill }
        var processedImage: MessageAttachment?
        if let image {
            if let url = image.fileURL {
                processedImage = try await Task.detached { try AttachmentProcessor.processFileURL(url, imageOnly: true) }.value
            } else {
                let rawData = image.data
                let filename = image.filename
                guard let att = await Task.detached(operation: {
                    AttachmentProcessor.processImageData(rawData, suggestedName: filename)
                }).value else {
                    throw AttachmentError.unreadableImage
                }
                processedImage = att
            }
        }
        try Task.checkCancellation()
        try ShortcutService.requireUnlocked(since: lock)

        let context = AppRuntime.persistence.container.mainContext
        let chosenModelID = try ShortcutService.resolveSkillModelID(preferredModelID: model?.id, requiresVision: processedImage != nil, context: context)

        let recipient = try ShortcutService.recipientSnapshot(for: chosenModelID, context: context)
        if !AppCompliance.hasAcceptedAIDisclosure() {
            let dialog: IntentDialog = processedImage != nil
                ? "将所选图片和问题发给 \(recipient.label)。同意此次及后续主动发起的 AI 请求？可在「夜奔」中撤回。"
                : "将问题发给 \(recipient.label)。同意此次及后续主动发起的 AI 请求？可在「夜奔」中撤回。"
            try await requestConfirmation(dialog: dialog)
            try Task.checkCancellation()
            try ShortcutService.requireUnlocked(since: lock)
            guard try ShortcutService.recipientSnapshot(for: chosenModelID, context: context) == recipient else {
                throw AppCompliance.RequestChanged()
            }
            AppCompliance.setAcceptedAIDisclosure(true)
        }

        try ShortcutService.requireUnlocked(since: lock)
        try Task.checkCancellation()
        try ShortcutService.requireUnlocked(since: lock)
        guard try ShortcutService.recipientSnapshot(for: chosenModelID, context: context) == recipient else {
            throw AppCompliance.RequestChanged()
        }

        let conversation = try ShortcutService.startSkill(
            skill: skill,
            rawInput: input ?? "",
            modelID: chosenModelID,
            image: processedImage,
            context: context
        )
        return try await answer(in: conversation)
    }
}

@available(iOS, introduced: 16.4, deprecated: 26.0)
extension RunSkillIntent: ForegroundContinuableIntent {}
