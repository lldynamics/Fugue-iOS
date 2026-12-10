import Foundation

enum MeetingMinutesPromptBuilder {
    static let actionFormat = String(localized: "在单独的待办小节用 Markdown 清单逐项列出，例如 `- [ ] 事项 | YYYY-MM-DD`。负责人写进事项。仅在原文给出期限时填写实际日期，可附 HH:mm；没有期限就省略竖线和日期。")

    static func buildPrompt(
        transcript: String,
        sourceLabel: String? = nil,
        mode: TranscriptActionMode,
        date: Date = Date()
    ) -> String {
        let cleanTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTranscript.isEmpty else { return "" }
        if mode == .insertRaw {
            return cleanTranscript
        }

        let sourceLine: String
        if let label = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            sourceLine = String(localized: "（来源：\(label)）")
        } else {
            sourceLine = ""
        }

        switch mode {
        case .meetingMinutes:
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = .current
            df.dateFormat = "yyyy-MM-dd"
            let dateStr = df.string(from: date)
            let header = String(localized: """
            请根据以下语音转写文本整理一份结构清晰的「会议纪要与行动项」\(sourceLine)（参考日期：\(dateStr)）：

            要求：
            1. **一句话结论 (TL;DR)**：提炼核心议题与最终结论。
            2. **关键讨论要点**：按主题分点列出重要信息、共识与分歧（去除口水话与重复）。
            3. **待办行动项与日程**：列出具体待办、负责人（如提及），若涉及具体时间或截止日期请换算为明确日期时间格式（例如 `YYYY-MM-DD HH:mm` 或 `YYYY-MM-DD`）。
            4. **待确认问题**：如有遗留问题请单独标出；全篇请保持客观、忠于原文。
            """)
            return """
            \(header)
            \(actionFormat)

            <transcript>
            \(cleanTranscript)
            </transcript>
            """

        case .voiceNoteCleanup:
            let header = String(localized: """
            请将以下语音口述转写整理为通顺、精炼、可直接转发微信或办公软件的书面文字\(sourceLine)：

            要求：
            1. 去除口头禅（嗯、啊、那个等）、重复与明显语病，补全标点并合理分段。
            2. 如包含多个事项或要点，请使用简洁条理的编号/要点列表呈现。
            3. 忠实保留原意，不要凭空增删事实或数据。
            """)
            return """
            \(header)

            <transcript>
            \(cleanTranscript)
            </transcript>
            """

        case .insertRaw:
            return cleanTranscript
        }
    }
}
