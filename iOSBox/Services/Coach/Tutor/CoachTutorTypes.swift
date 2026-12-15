import Foundation
import FugueCore

enum CoachTutorError: LocalizedError {
    case noReadyModel
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .noReadyModel:
            return String(localized: "尚未配置可用的 AI 模型，请先在设置或底部连接服务商。")
        case .invalidJSON:
            return String(localized: "模型返回的课程格式未能解析，请重试或切换其他模型。")
        }
    }
}

typealias CoachTutorTarget = (target: ResolvedModelTarget, provider: ProviderConfig, spec: ModelSpec)

struct RoleplayExchangeResponse: Sendable {
    let tutorReply: String
    let tutorHintZh: String?
    let grammarCorrection: String?
    let nativeRecast: String?
    let blindspotPattern: String?
}

struct BatchSessionReviewResult: Sendable {
    let annotations: [RoleplayTurnAnnotation]
    let cards: [CoachReviewCard]
    let summary: String
}
