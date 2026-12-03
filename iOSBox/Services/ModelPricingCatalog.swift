import Foundation

enum ModelPricingCatalog {
    struct Preset: Identifiable, Equatable {
        let id: String
        let label: String
        let matchPrefixes: [String]
        let currency: String
        let inputPerMillion: Double
        let outputPerMillion: Double
        let cacheReadPerMillion: Double?
        let cacheWritePerMillion: Double?
        var audioRates: PracticeAudioRates? = nil
    }

    static var presets: [Preset] {
        [
        Preset(
            id: "gpt-4.1",
            label: "OpenAI GPT-4.1 ($2 / $8)",
            matchPrefixes: ["gpt-4.1"],
            currency: "USD",
            inputPerMillion: 2.0,
            outputPerMillion: 8.0,
            cacheReadPerMillion: 0.5,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-4.1-mini",
            label: "OpenAI GPT-4.1 mini ($0.4 / $1.6)",
            matchPrefixes: ["gpt-4.1-mini"],
            currency: "USD",
            inputPerMillion: 0.4,
            outputPerMillion: 1.6,
            cacheReadPerMillion: 0.1,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-4.1-nano",
            label: "OpenAI GPT-4.1 nano ($0.1 / $0.4)",
            matchPrefixes: ["gpt-4.1-nano"],
            currency: "USD",
            inputPerMillion: 0.1,
            outputPerMillion: 0.4,
            cacheReadPerMillion: 0.025,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-4o-mini",
            label: "OpenAI GPT-4o mini ($0.15 / $0.6)",
            matchPrefixes: ["gpt-4o-mini"],
            currency: "USD",
            inputPerMillion: 0.15,
            outputPerMillion: 0.60,
            cacheReadPerMillion: 0.075,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-4o",
            label: "OpenAI GPT-4o ($2.5 / $10)",
            matchPrefixes: ["gpt-4o", "chatgpt-4o"],
            currency: "USD",
            inputPerMillion: 2.5,
            outputPerMillion: 10.0,
            cacheReadPerMillion: 1.25,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "o4-mini",
            label: "OpenAI o4-mini / o3-mini ($1.1 / $4.4)",
            matchPrefixes: ["o4-mini", "o3-mini"],
            currency: "USD",
            inputPerMillion: 1.1,
            outputPerMillion: 4.4,
            cacheReadPerMillion: 0.275,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "o3",
            label: "OpenAI o3 ($2 / $8)",
            matchPrefixes: ["o3"],
            currency: "USD",
            inputPerMillion: 2.0,
            outputPerMillion: 8.0,
            cacheReadPerMillion: 0.5,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "claude-sonnet-4",
            label: "Claude Sonnet 4 / 4.5 / 3.7 ($3 / $15)",
            matchPrefixes: ["claude-sonnet-4", "claude-3-7-sonnet", "claude-3-5-sonnet"],
            currency: "USD",
            inputPerMillion: 3.0,
            outputPerMillion: 15.0,
            cacheReadPerMillion: 0.30,
            cacheWritePerMillion: 3.75
        ),
        Preset(
            id: "claude-opus-4-5",
            label: "Claude Opus 4.5 / 4.6 / 4.7 ($5 / $25)",
            matchPrefixes: [
                "claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5",
                "claude-opus-4.7", "claude-opus-4.6", "claude-opus-4.5"
            ],
            currency: "USD",
            inputPerMillion: 5.0,
            outputPerMillion: 25.0,
            cacheReadPerMillion: 0.50,
            cacheWritePerMillion: 6.25
        ),
        Preset(
            id: "claude-opus-4",
            label: "Claude Opus 4 / 4.1 ($15 / $75)",
            matchPrefixes: ["claude-opus-4"],
            currency: "USD",
            inputPerMillion: 15.0,
            outputPerMillion: 75.0,
            cacheReadPerMillion: 1.50,
            cacheWritePerMillion: 18.75
        ),
        Preset(
            id: "claude-haiku",
            label: "Claude Haiku 3.5 / 4 ($0.8 / $4)",
            matchPrefixes: ["claude-3-5-haiku", "claude-haiku-4"],
            currency: "USD",
            inputPerMillion: 0.80,
            outputPerMillion: 4.0,
            cacheReadPerMillion: 0.08,
            cacheWritePerMillion: 1.0
        ),
        Preset(
            id: "deepseek-reasoner",
            label: String(localized: "DeepSeek-R1 官方 (CNY ¥4 / ¥16)"),
            matchPrefixes: ["deepseek-reasoner", "deepseek-r1"],
            currency: "CNY",
            inputPerMillion: 4.0,
            outputPerMillion: 16.0,
            cacheReadPerMillion: 1.0,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "deepseek-chat",
            label: String(localized: "DeepSeek-V3 官方 (CNY ¥2 / ¥8)"),
            matchPrefixes: ["deepseek-chat", "deepseek-v3"],
            currency: "CNY",
            inputPerMillion: 2.0,
            outputPerMillion: 8.0,
            cacheReadPerMillion: 0.5,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gemini-2.5-pro",
            label: "Gemini 2.5 Pro ($1.25 / $10)",
            matchPrefixes: ["gemini-2.5-pro", "gemini-3-pro"],
            currency: "USD",
            inputPerMillion: 1.25,
            outputPerMillion: 10.0,
            cacheReadPerMillion: 0.31,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gemini-2.5-flash-lite",
            label: "Gemini 2.5 Flash-Lite / 2.0 Flash ($0.1 / $0.4)",
            matchPrefixes: ["gemini-2.5-flash-lite", "gemini-2.0-flash-lite", "gemini-2.0-flash"],
            currency: "USD",
            inputPerMillion: 0.10,
            outputPerMillion: 0.40,
            cacheReadPerMillion: 0.025,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gemini-2.5-flash",
            label: "Gemini 2.5 Flash ($0.3 / $2.5)",
            matchPrefixes: ["gemini-2.5-flash", "gemini-3-flash"],
            currency: "USD",
            inputPerMillion: 0.30,
            outputPerMillion: 2.50,
            cacheReadPerMillion: 0.075,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 1.00, cachedInput: 0.10)
        ),
        Preset(
            id: "gemini-2.5-flash-native-audio",
            label: "Gemini 2.5 Flash Native Audio ($0.5 / $2 · Audio $3 / $12)",
            matchPrefixes: [
                "gemini-2.5-flash-native-audio",
                "gemini-2.5-flash-preview-native-audio",
                "gemini-2.5-flash-exp-native-audio",
                "gemini-2.0-flash-live"
            ],
            currency: "USD",
            inputPerMillion: 0.50,
            outputPerMillion: 2.00,
            cacheReadPerMillion: 0.05,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 3.00, output: 12.00, cachedInput: 0.30)
        ),
        Preset(
            id: "gpt-realtime-mini",
            label: "OpenAI Realtime Mini ($0.6 / $2.4 · Audio $10 / $20)",
            matchPrefixes: ["gpt-realtime-mini", "gpt-4o-mini-realtime"],
            currency: "USD",
            inputPerMillion: 0.60,
            outputPerMillion: 2.40,
            cacheReadPerMillion: 0.30,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 10.0, output: 20.0, cachedInput: 0.30)
        ),
        Preset(
            id: "gpt-realtime",
            label: "OpenAI Realtime ($4 / $16 · Audio $32 / $64)",
            matchPrefixes: ["gpt-realtime", "gpt-4o-realtime"],
            currency: "USD",
            inputPerMillion: 4.0,
            outputPerMillion: 16.0,
            cacheReadPerMillion: 0.40,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 32.0, output: 64.0, cachedInput: 0.40)
        ),
        Preset(
            id: "gpt-4o-mini-transcribe",
            label: "OpenAI GPT-4o mini Transcribe ($0.003/min)",
            matchPrefixes: ["gpt-4o-mini-transcribe"],
            currency: "USD",
            inputPerMillion: 1.25,
            outputPerMillion: 5.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 3.0, perMinute: 0.003)
        ),
        Preset(
            id: "gpt-4o-transcribe",
            label: "OpenAI GPT-4o Transcribe ($0.006/min)",
            matchPrefixes: ["gpt-4o-transcribe"],
            currency: "USD",
            inputPerMillion: 2.50,
            outputPerMillion: 10.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(input: 6.0, perMinute: 0.006)
        ),
        Preset(
            id: "whisper-1",
            label: "OpenAI Whisper-1 ($0.006/min)",
            matchPrefixes: ["whisper-1"],
            currency: "USD",
            inputPerMillion: 0.0,
            outputPerMillion: 0.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil,
            audioRates: PracticeAudioRates(perMinute: 0.006)
        ),
        Preset(
            id: "tts-1-hd",
            label: "OpenAI TTS-1 HD ($30 / 1M chars)",
            matchPrefixes: ["tts-1-hd"],
            currency: "USD",
            inputPerMillion: 30.0,
            outputPerMillion: 0.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "tts-1",
            label: "OpenAI TTS-1 ($15 / 1M chars)",
            matchPrefixes: ["tts-1"],
            currency: "USD",
            inputPerMillion: 15.0,
            outputPerMillion: 0.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-4o-mini-tts",
            label: "OpenAI GPT-4o mini TTS ($12 / 1M chars)",
            matchPrefixes: ["gpt-4o-mini-tts"],
            currency: "USD",
            inputPerMillion: 12.0,
            outputPerMillion: 0.0,
            cacheReadPerMillion: nil,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-6.2-sol",
            label: "OpenAI GPT-6.2 Sol ($2.5 / $15)",
            matchPrefixes: ["gpt-6.2-sol", "gpt-5.4", "gpt-5.2", "gpt-5"],
            currency: "USD",
            inputPerMillion: 2.5,
            outputPerMillion: 15.0,
            cacheReadPerMillion: 0.25,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-6.2-astra",
            label: "OpenAI GPT-6.2 Astra ($1.25 / $10)",
            matchPrefixes: ["gpt-6.2-astra", "gpt-5-mini", "gpt-5.1"],
            currency: "USD",
            inputPerMillion: 1.25,
            outputPerMillion: 10.0,
            cacheReadPerMillion: 0.125,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gpt-6-luna",
            label: "OpenAI GPT-6 Luna ($0.25 / $2)",
            matchPrefixes: ["gpt-6-luna", "gpt-5-nano"],
            currency: "USD",
            inputPerMillion: 0.25,
            outputPerMillion: 2.0,
            cacheReadPerMillion: 0.025,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "claude-opus-5-5",
            label: "Claude Opus 5.5 ($5 / $25)",
            matchPrefixes: ["claude-opus-5-5", "claude-opus-5"],
            currency: "USD",
            inputPerMillion: 5.0,
            outputPerMillion: 25.0,
            cacheReadPerMillion: 0.50,
            cacheWritePerMillion: 6.25
        ),
        Preset(
            id: "claude-sonnet-5-5",
            label: "Claude Sonnet 5.5 ($3 / $15)",
            matchPrefixes: ["claude-sonnet-5-5", "claude-sonnet-5", "claude-fable-5-2"],
            currency: "USD",
            inputPerMillion: 3.0,
            outputPerMillion: 15.0,
            cacheReadPerMillion: 0.30,
            cacheWritePerMillion: 3.75
        ),
        Preset(
            id: "gemini-4-pro",
            label: "Gemini 4 Pro ($1.25 / $10)",
            matchPrefixes: ["gemini-4-pro", "gemini-4.0-pro", "gemini-3-pro", "gemini-3.5-pro"],
            currency: "USD",
            inputPerMillion: 1.25,
            outputPerMillion: 10.0,
            cacheReadPerMillion: 0.31,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "gemini-4-flash",
            label: "Gemini 4 Flash / 3.8 Flash ($0.3 / $2.5)",
            matchPrefixes: ["gemini-4-flash", "gemini-4.0-flash", "gemini-3.8-flash", "gemini-3-flash"],
            currency: "USD",
            inputPerMillion: 0.30,
            outputPerMillion: 2.50,
            cacheReadPerMillion: 0.075,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "deepseek-v4-pro",
            label: "DeepSeek V4 Pro (¥4 / ¥16)",
            matchPrefixes: ["deepseek-v4-pro", "deepseek-v4"],
            currency: "CNY",
            inputPerMillion: 4.0,
            outputPerMillion: 16.0,
            cacheReadPerMillion: 1.0,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "deepseek-flash",
            label: "DeepSeek Flash (¥1 / ¥4)",
            matchPrefixes: ["deepseek-flash"],
            currency: "CNY",
            inputPerMillion: 1.0,
            outputPerMillion: 4.0,
            cacheReadPerMillion: 0.25,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "grok-4",
            label: "xAI Grok 4 / 3 ($3 / $15)",
            matchPrefixes: ["grok-4", "grok-3"],
            currency: "USD",
            inputPerMillion: 3.0,
            outputPerMillion: 15.0,
            cacheReadPerMillion: 0.75,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "qwen-max",
            label: "Qwen Max / Qwen3 (¥2.4 / ¥9.6)",
            matchPrefixes: ["qwen-max", "qwen3-max", "qwen3"],
            currency: "CNY",
            inputPerMillion: 2.4,
            outputPerMillion: 9.6,
            cacheReadPerMillion: 0.6,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "kimi-k2",
            label: "Kimi K2 (¥4 / ¥16)",
            matchPrefixes: ["kimi-k2", "moonshot-v1"],
            currency: "CNY",
            inputPerMillion: 4.0,
            outputPerMillion: 16.0,
            cacheReadPerMillion: 1.0,
            cacheWritePerMillion: nil
        ),
        Preset(
            id: "glm-4.5",
            label: "Zhipu GLM-4.5 / GLM-4 (¥2 / ¥8)",
            matchPrefixes: ["glm-4.5", "glm-4"],
            currency: "CNY",
            inputPerMillion: 2.0,
            outputPerMillion: 8.0,
            cacheReadPerMillion: 0.5,
            cacheWritePerMillion: nil
        )
        ]
    }

    private static let usdDeepSeekReasoner = Preset(
        id: "deepseek-reasoner",
        label: "DeepSeek-R1 ($0.55 / $2.19)",
        matchPrefixes: ["deepseek-reasoner", "deepseek-r1"],
        currency: "USD",
        inputPerMillion: 0.55,
        outputPerMillion: 2.19,
        cacheReadPerMillion: 0.14,
        cacheWritePerMillion: nil
    )

    private static let usdDeepSeekChat = Preset(
        id: "deepseek-chat",
        label: "DeepSeek-V3 ($0.27 / $1.10)",
        matchPrefixes: ["deepseek-chat", "deepseek-v3"],
        currency: "USD",
        inputPerMillion: 0.27,
        outputPerMillion: 1.10,
        cacheReadPerMillion: 0.07,
        cacheWritePerMillion: nil
    )

    static func isUSDAggregator(baseURL: String?) -> Bool {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let candidate = raw.contains("://") ? raw : "https://\(raw)"
        guard let host = URLComponents(string: candidate)?.host?.lowercased() else {
            return false
        }
        let usdDomains = [
            "openrouter.ai",
            "together.xyz",
            "together.ai",
            "fireworks.ai",
            "groq.com",
            "deepinfra.com",
            "siliconflow.com",
            "cerebras.ai",
            "sambanova.ai",
            "hyperbolic.xyz",
            "nebius.com"
        ]
        return usdDomains.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// Matches the most specific preset (longest matching token) against a model ID using token boundaries,
    /// using USD rates when `baseURL` points to a known USD-billed aggregator/router.
    static func match(modelID: String, baseURL: String? = nil) -> Preset? {
        let lower = modelID.lowercased()
        var best: (preset: Preset, length: Int)?
        for preset in presets {
            if preset.id == "o3" && lower.contains("o3-pro") { continue }
            for token in preset.matchPrefixes where containsToken(token, in: lower) {
                if best == nil || token.count > best!.length {
                    best = (preset, token.count)
                }
            }
        }
        guard let matched = best?.preset else { return nil }
        if matched.currency == "CNY" && isUSDAggregator(baseURL: baseURL) {
            switch matched.id {
            case "deepseek-reasoner":
                return usdDeepSeekReasoner
            case "deepseek-chat":
                return usdDeepSeekChat
            default:
                let fx = 7.2
                return Preset(
                    id: matched.id,
                    label: matched.label,
                    matchPrefixes: matched.matchPrefixes,
                    currency: "USD",
                    inputPerMillion: (matched.inputPerMillion / fx * 1000).rounded() / 1000,
                    outputPerMillion: (matched.outputPerMillion / fx * 1000).rounded() / 1000,
                    cacheReadPerMillion: matched.cacheReadPerMillion.map { ($0 / fx * 1000).rounded() / 1000 },
                    cacheWritePerMillion: matched.cacheWritePerMillion.map { ($0 / fx * 1000).rounded() / 1000 }
                )
            }
        }
        return matched
    }

    private static func isASCIIAlphanumeric(_ char: Character) -> Bool {
        char.isASCII && (char.isLetter || char.isNumber)
    }

    private static func containsToken(_ token: String, in text: String) -> Bool {
        var searchRange = text.startIndex..<text.endIndex
        while let match = text.range(of: token, range: searchRange) {
            let validStart: Bool
            if match.lowerBound == text.startIndex {
                validStart = true
            } else {
                let prev = text[text.index(before: match.lowerBound)]
                validStart = !isASCIIAlphanumeric(prev)
            }
            let validEnd: Bool
            if match.upperBound == text.endIndex {
                validEnd = true
            } else {
                let next = text[match.upperBound]
                validEnd = !isASCIIAlphanumeric(next)
            }
            if validStart && validEnd {
                return true
            }
            searchRange = text.index(after: match.lowerBound)..<text.endIndex
        }
        return false
    }

    /// A partial custom tariff (including a zero price) must never be replaced by a catalog guess.
    static func pricingForBackfill(_ model: ModelSpec, baseURL: String) -> ModelSpec? {
        let rates = [model.inputPricePerMillion, model.outputPricePerMillion, model.cacheReadPricePerMillion,
                     model.cacheWritePricePerMillion, model.longContextInputPricePerMillion,
                     model.longContextOutputPricePerMillion, model.longContextCachedInputPricePerMillion]
        if model.audioRates != nil || rates.contains(where: { $0 != nil }) { return model }
        guard let preset = match(modelID: model.id, baseURL: baseURL) else { return nil }
        var priced = model
        apply(preset, to: &priced)
        return priced
    }

    static func apply(_ preset: Preset, to spec: inout ModelSpec) {
        spec.inputPricePerMillion = preset.inputPerMillion
        spec.outputPricePerMillion = preset.outputPerMillion
        spec.cacheReadPricePerMillion = preset.cacheReadPerMillion
        spec.cacheWritePricePerMillion = preset.cacheWritePerMillion
        spec.audioRates = preset.audioRates
        spec.priceCurrency = preset.currency
        spec.priceSource = .manual
    }
}
