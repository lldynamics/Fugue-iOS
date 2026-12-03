import Foundation
import os
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Unified gateway for on-device Apple Foundation Models (`SystemLanguageModel`) tasks:
/// conversation titles, rolling context summaries, friend/personal memory extraction, and local excerpt actions.
/// Runs strictly on-device with zero network traffic and zero token cost.
enum OnDeviceAssistantService {
    enum Availability: Equatable, Sendable {
        case available
        case deviceNotEligible
        case appleIntelligenceNotEnabled
        case modelNotReady
        case unsupportedOS
        case unavailable

        var isAvailable: Bool { self == .available }

        var statusLabel: String {
            switch self {
            case .available:
                return String(localized: "可用 · 零费用离线运行")
            case .deviceNotEligible:
                return String(localized: "当前设备不支持 Apple 端侧模型")
            case .appleIntelligenceNotEnabled:
                return String(localized: "未开启 Apple 智能，将自动回退云端模型")
            case .modelNotReady:
                return String(localized: "Apple 端侧模型尚未就绪，将自动回退云端模型")
            case .unsupportedOS:
                return String(localized: "需要 iOS / iPadOS 26 及以上系统")
            case .unavailable:
                return String(localized: "Apple 端侧模型当前不可用")
            }
        }

        var errorMessage: String {
            switch self {
            case .available:
                return ""
            case .deviceNotEligible:
                return String(localized: "系统判定此设备当前不符合使用 Apple 端侧模型的条件。")
            case .appleIntelligenceNotEnabled:
                return String(localized: "请在系统设置中开启 Apple 智能，然后重试。")
            case .modelNotReady:
                return String(localized: "Apple 端侧模型尚未就绪，请稍后重试。")
            case .unsupportedOS:
                return String(localized: "本机生成需要 iOS 或 iPadOS 26 及以上版本和受支持的设备。")
            case .unavailable:
                return String(localized: "Apple 端侧模型当前不可用。")
            }
        }
    }

    enum ServiceError: LocalizedError {
        case unavailable(Availability)
        case emptyResponse

        var errorDescription: String? {
            switch self {
            case .unavailable(let availability):
                return availability.errorMessage
            case .emptyResponse:
                return String(localized: "本机模型未返回有效结果。")
            }
        }
    }

    typealias Responder = @Sendable (_ instructions: String, _ prompt: String) async throws -> String

    private struct TestHooks: Sendable {
        var availabilityOverride: Availability?
        var responderOverride: Responder?
    }

    private static let hooks = OSAllocatedUnfairLock(initialState: TestHooks())

    /// Test-only hook installation for deterministic unit testing without live Apple Intelligence hardware.
    static func setTestHooks(availability: Availability?, responder: Responder?) {
        hooks.withLock {
            $0.availabilityOverride = availability
            $0.responderOverride = responder
        }
    }

    static func resetTestHooks() {
        setTestHooks(availability: nil, responder: nil)
    }

    static func availability() -> Availability {
        if let override = hooks.withLock({ $0.availabilityOverride }) {
            return override
        }
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(.deviceNotEligible):
                return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled):
                return .appleIntelligenceNotEnabled
            case .unavailable(.modelNotReady):
                return .modelNotReady
            default:
                return .unavailable
            }
        }
        #endif
        return .unsupportedOS
    }

    static var isAvailable: Bool {
        availability().isAvailable
    }

    @MainActor
    static var shouldUseForUtilityTasks: Bool {
        AppPreferences.shared.preferOnDeviceUtilityTasks && isAvailable
    }

    /// Safe character cap for Apple's on-device Foundation Models (~4K token context budget).
    static let maxOnDeviceInputCharacters = 9_000

    static func respond(
        instructions: String,
        prompt: String,
        maxInputCharacters: Int = maxOnDeviceInputCharacters
    ) async throws -> String {
        try Task.checkCancellation()
        let status = availability()
        guard status.isAvailable else {
            throw ServiceError.unavailable(status)
        }
        let boundedPrompt = String(prompt.prefix(max(512, maxInputCharacters)))
        let raw: String
        if let override = hooks.withLock({ $0.responderOverride }) {
            raw = try await override(instructions, boundedPrompt)
        } else {
            #if canImport(FoundationModels)
            if #available(iOS 26, macOS 26, *) {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                raw = try await session.respond(to: boundedPrompt).content
            } else {
                throw ServiceError.unavailable(.unsupportedOS)
            }
            #else
            throw ServiceError.unavailable(.unsupportedOS)
            #endif
        }
        try Task.checkCancellation()
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw ServiceError.emptyResponse
        }
        return cleaned
    }

    // MARK: - Specialized On-Device Utility Tasks

    static func generateTitle(userExcerpt: String, assistantExcerpt: String) async throws -> String {
        let instructions = "Summarize the conversation topic into a concise plain-text title (max 14 characters in Chinese or 6 words in English). Output only the title without quotes or trailing punctuation."
        let prompt = "User: \(String(userExcerpt.prefix(400)))\n\nAssistant: \(String(assistantExcerpt.prefix(500)))"
        let raw = try await respond(instructions: instructions, prompt: prompt, maxInputCharacters: 2_000)
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'「」《》。.!")))
        guard !cleaned.isEmpty else { throw ServiceError.emptyResponse }
        return String(cleaned.prefix(32))
    }

    static func summarizeConversation(prompt: String) async throws -> String {
        try await respond(
            instructions: RollingContextSummaryStore.systemInstruction,
            prompt: prompt,
            maxInputCharacters: maxOnDeviceInputCharacters
        )
    }

    static func extractFriendMemory(systemPrompt: String, userPayload: String) async throws -> String {
        try await respond(
            instructions: systemPrompt,
            prompt: userPayload,
            maxInputCharacters: maxOnDeviceInputCharacters
        )
    }

    static func processExcerpt(action: String, input: String) async throws -> String {
        try await respond(
            instructions: "按用户指定的操作处理引文，保留原文语言。",
            prompt: "\(action)：\n\(input)",
            maxInputCharacters: maxOnDeviceInputCharacters
        )
    }

    /// Extracts up to 3 concise durable personal memory facts locally, deduplicated against existing memories.
    static func extractPersonalMemoryCandidates(
        from dialogue: String,
        existingMemories: [String]
    ) async throws -> [String] {
        let instructions = """
        Extract up to 3 durable, concrete user preferences, identity facts, or recurring workflows from the dialogue.
        Output ONLY a JSON string array like ["fact 1", "fact 2"], or [] if nothing durable should be saved.
        Skip transient questions, avoid duplicating existing memories, and keep each item under 120 characters in the user's language.
        """
        let existingBlock = existingMemories.prefix(30).joined(separator: "\n- ")
        let prompt = """
        Existing memories:
        \(existingBlock.isEmpty ? "(none)" : "- " + existingBlock)

        Dialogue:
        \(String(dialogue.prefix(6_000)))
        """
        let raw = try await respond(instructions: instructions, prompt: prompt, maxInputCharacters: maxOnDeviceInputCharacters)
        let candidates = parseStringArray(from: raw)
        let existingNormalized = Set(existingMemories.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var seen = existingNormalized
        var unique: [String] = []
        for item in candidates {
            let trimmed = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PersonalMemory.maximumCharacters))
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            unique.append(trimmed)
            if unique.count >= 3 { break }
        }
        return unique
    }

    private static func parseStringArray(from raw: String) -> [String] {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 3, lines.last?.trimmingCharacters(in: .whitespacesAndNewlines) == "```" {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        if let start = text.firstIndex(of: "["), let end = text.lastIndex(of: "]"), start <= end {
            let slice = String(text[start...end])
            if let decoded = try? JSONDecoder().decode([String].self, from: Data(slice.utf8)) {
                return decoded
            }
        }
        return []
    }
}
