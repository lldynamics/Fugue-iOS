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

        fileprivate static func usd(
            _ id: String, _ label: String, _ prefixes: [String],
            in input: Double, out output: Double,
            read: Double? = nil, write: Double? = nil, audio: PracticeAudioRates? = nil
        ) -> Self {
            Preset(id: id, label: label, matchPrefixes: prefixes, currency: "USD",
                   inputPerMillion: input, outputPerMillion: output,
                   cacheReadPerMillion: read, cacheWritePerMillion: write, audioRates: audio)
        }

        fileprivate static func cny(
            _ id: String, _ label: String, _ prefixes: [String],
            in input: Double, out output: Double,
            read: Double? = nil, write: Double? = nil
        ) -> Self {
            Preset(id: id, label: label, matchPrefixes: prefixes, currency: "CNY",
                   inputPerMillion: input, outputPerMillion: output,
                   cacheReadPerMillion: read, cacheWritePerMillion: write)
        }
    }

    static var presets: [Preset] {
        [
            .usd("gpt-4.1", "OpenAI GPT-4.1 ($2 / $8)", ["gpt-4.1"], in: 2.0, out: 8.0, read: 0.5),
            .usd("gpt-4.1-mini", "OpenAI GPT-4.1 mini ($0.4 / $1.6)", ["gpt-4.1-mini"], in: 0.4, out: 1.6, read: 0.1),
            .usd("gpt-4.1-nano", "OpenAI GPT-4.1 nano ($0.1 / $0.4)", ["gpt-4.1-nano"], in: 0.1, out: 0.4, read: 0.025),
            .usd("gpt-4o-mini", "OpenAI GPT-4o mini ($0.15 / $0.6)", ["gpt-4o-mini"], in: 0.15, out: 0.60, read: 0.075),
            .usd("gpt-4o", "OpenAI GPT-4o ($2.5 / $10)", ["gpt-4o", "chatgpt-4o"], in: 2.5, out: 10.0, read: 1.25),
            .usd("o4-mini", "OpenAI o4-mini / o3-mini ($1.1 / $4.4)", ["o4-mini", "o3-mini"], in: 1.1, out: 4.4, read: 0.275),
            .usd("o3", "OpenAI o3 ($2 / $8)", ["o3"], in: 2.0, out: 8.0, read: 0.5),
            .usd("claude-sonnet-4", "Claude Sonnet 4 / 4.5 / 3.7 ($3 / $15)", ["claude-sonnet-4", "claude-3-7-sonnet", "claude-3-5-sonnet"], in: 3.0, out: 15.0, read: 0.30, write: 3.75),
            .usd("claude-opus-4-5", "Claude Opus 4.5 / 4.6 / 4.7 ($5 / $25)", ["claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5", "claude-opus-4.7", "claude-opus-4.6", "claude-opus-4.5"], in: 5.0, out: 25.0, read: 0.50, write: 6.25),
            .usd("claude-opus-4", "Claude Opus 4 / 4.1 ($15 / $75)", ["claude-opus-4"], in: 15.0, out: 75.0, read: 1.50, write: 18.75),
            .usd("claude-haiku", "Claude Haiku 3.5 / 4 ($0.8 / $4)", ["claude-3-5-haiku", "claude-haiku-4"], in: 0.80, out: 4.0, read: 0.08, write: 1.0),
            .cny("deepseek-reasoner", String(localized: "DeepSeek-R1 官方 (CNY ¥4 / ¥16)"), ["deepseek-reasoner", "deepseek-r1"], in: 4.0, out: 16.0, read: 1.0),
            .cny("deepseek-chat", String(localized: "DeepSeek-V3 官方 (CNY ¥2 / ¥8)"), ["deepseek-chat", "deepseek-v3"], in: 2.0, out: 8.0, read: 0.5),
            .usd("gemini-2.5-pro", "Gemini 2.5 Pro ($1.25 / $10)", ["gemini-2.5-pro", "gemini-3-pro"], in: 1.25, out: 10.0, read: 0.31),
            .usd("gemini-2.5-flash-lite", "Gemini 2.5 Flash-Lite / 2.0 Flash ($0.1 / $0.4)", ["gemini-2.5-flash-lite", "gemini-2.0-flash-lite", "gemini-2.0-flash"], in: 0.10, out: 0.40, read: 0.025),
            .usd("gemini-2.5-flash", "Gemini 2.5 Flash ($0.3 / $2.5)", ["gemini-2.5-flash", "gemini-3-flash"], in: 0.30, out: 2.50, read: 0.075, audio: PracticeAudioRates(input: 1.00, cachedInput: 0.10)),
            .usd("gemini-2.5-flash-native-audio", "Gemini 2.5 Flash Native Audio ($0.5 / $2 · Audio $3 / $12)", ["gemini-2.5-flash-native-audio", "gemini-2.5-flash-preview-native-audio", "gemini-2.5-flash-exp-native-audio", "gemini-2.0-flash-live"], in: 0.50, out: 2.00, read: 0.05, audio: PracticeAudioRates(input: 3.00, output: 12.00, cachedInput: 0.30)),
            .usd("gpt-realtime-mini", "OpenAI Realtime Mini ($0.6 / $2.4 · Audio $10 / $20)", ["gpt-realtime-mini", "gpt-4o-mini-realtime"], in: 0.60, out: 2.40, read: 0.30, audio: PracticeAudioRates(input: 10.0, output: 20.0, cachedInput: 0.30)),
            .usd("gpt-realtime", "OpenAI Realtime ($4 / $16 · Audio $32 / $64)", ["gpt-realtime", "gpt-4o-realtime"], in: 4.0, out: 16.0, read: 0.40, audio: PracticeAudioRates(input: 32.0, output: 64.0, cachedInput: 0.40)),
            .usd("gpt-4o-mini-transcribe", "OpenAI GPT-4o mini Transcribe ($0.003/min)", ["gpt-4o-mini-transcribe"], in: 1.25, out: 5.0, audio: PracticeAudioRates(input: 3.0, perMinute: 0.003)),
            .usd("gpt-4o-transcribe", "OpenAI GPT-4o Transcribe ($0.006/min)", ["gpt-4o-transcribe"], in: 2.50, out: 10.0, audio: PracticeAudioRates(input: 6.0, perMinute: 0.006)),
            .usd("whisper-1", "OpenAI Whisper-1 ($0.006/min)", ["whisper-1"], in: 0.0, out: 0.0, audio: PracticeAudioRates(perMinute: 0.006)),
            .usd("tts-1-hd", "OpenAI TTS-1 HD ($30 / 1M chars)", ["tts-1-hd"], in: 30.0, out: 0.0),
            .usd("tts-1", "OpenAI TTS-1 ($15 / 1M chars)", ["tts-1"], in: 15.0, out: 0.0),
            .usd("gpt-4o-mini-tts", "OpenAI GPT-4o mini TTS ($12 / 1M chars)", ["gpt-4o-mini-tts"], in: 12.0, out: 0.0),
            .usd("gpt-6.2-sol", "OpenAI GPT-6.2 Sol ($2.5 / $15)", ["gpt-6.2-sol", "gpt-5.4", "gpt-5.2", "gpt-5"], in: 2.5, out: 15.0, read: 0.25),
            .usd("gpt-6.2-astra", "OpenAI GPT-6.2 Astra ($1.25 / $10)", ["gpt-6.2-astra", "gpt-5-mini", "gpt-5.1"], in: 1.25, out: 10.0, read: 0.125),
            .usd("gpt-6-luna", "OpenAI GPT-6 Luna ($0.25 / $2)", ["gpt-6-luna", "gpt-5-nano"], in: 0.25, out: 2.0, read: 0.025),
            .usd("claude-opus-5-5", "Claude Opus 5.5 ($5 / $25)", ["claude-opus-5-5", "claude-opus-5"], in: 5.0, out: 25.0, read: 0.50, write: 6.25),
            .usd("claude-sonnet-5-5", "Claude Sonnet 5.5 ($3 / $15)", ["claude-sonnet-5-5", "claude-sonnet-5", "claude-fable-5-2"], in: 3.0, out: 15.0, read: 0.30, write: 3.75),
            .usd("gemini-4-pro", "Gemini 4 Pro ($1.25 / $10)", ["gemini-4-pro", "gemini-4.0-pro", "gemini-3-pro", "gemini-3.5-pro"], in: 1.25, out: 10.0, read: 0.31),
            .usd("gemini-4-flash", "Gemini 4 Flash / 3.8 Flash ($0.3 / $2.5)", ["gemini-4-flash", "gemini-4.0-flash", "gemini-3.8-flash", "gemini-3-flash"], in: 0.30, out: 2.50, read: 0.075),
            .cny("deepseek-v4-pro", "DeepSeek V4 Pro (¥4 / ¥16)", ["deepseek-v4-pro", "deepseek-v4"], in: 4.0, out: 16.0, read: 1.0),
            .cny("deepseek-flash", "DeepSeek Flash (¥1 / ¥4)", ["deepseek-flash"], in: 1.0, out: 4.0, read: 0.25),
            .usd("grok-4", "xAI Grok 4 / 3 ($3 / $15)", ["grok-4", "grok-3"], in: 3.0, out: 15.0, read: 0.75),
            .cny("qwen-max", "Qwen Max / Qwen3 (¥2.4 / ¥9.6)", ["qwen-max", "qwen3-max", "qwen3"], in: 2.4, out: 9.6, read: 0.6),
            .cny("kimi-k2", "Kimi K2 (¥4 / ¥16)", ["kimi-k2", "moonshot-v1"], in: 4.0, out: 16.0, read: 1.0),
            .cny("glm-4.5", "Zhipu GLM-4.5 / GLM-4 (¥2 / ¥8)", ["glm-4.5", "glm-4"], in: 2.0, out: 8.0, read: 0.5)
        ]
    }

    private static let usdDeepSeekReasoner = Preset.usd("deepseek-reasoner", "DeepSeek-R1 ($0.55 / $2.19)", ["deepseek-reasoner", "deepseek-r1"], in: 0.55, out: 2.19, read: 0.14)
    private static let usdDeepSeekChat = Preset.usd("deepseek-chat", "DeepSeek-V3 ($0.27 / $1.10)", ["deepseek-chat", "deepseek-v3"], in: 0.27, out: 1.10, read: 0.07)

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
