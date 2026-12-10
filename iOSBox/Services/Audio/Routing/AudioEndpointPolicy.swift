import Foundation

/// Evaluates whether OpenAI-compatible provider endpoints support audio transcription or TTS
/// and resolves the preferred audio provider without falling back to chat-only relays.
enum AudioEndpointPolicy {
    private static let incompatibleAudioChatOnlyHosts: Set<String> = [
        "api.deepseek.com",
        "openrouter.ai",
        "generativelanguage.googleapis.com",
        "api.anthropic.com",
        "api.x.ai",
        "api.perplexity.ai",
        "api.moonshot.cn",
        "api.moonshot.ai",
        "open.bigmodel.cn",
        "ark.cn-beijing.volces.com"
    ]

    static func supportsOpenAIAudioTranscriptions(baseURL: String) -> Bool {
        guard let parsed = normalizedHostAndPath(from: baseURL) else { return false }
        if parsed.path.hasSuffix("/audio/transcriptions") {
            return true
        }
        return !isKnownChatOnlyNonAudioEndpoint(host: parsed.host, path: parsed.path)
    }

    static func supportsOpenAIAudioSpeech(baseURL: String) -> Bool {
        guard let parsed = normalizedHostAndPath(from: baseURL) else { return false }
        if parsed.path.hasSuffix("/audio/speech") {
            return true
        }
        if parsed.host == "api.groq.com" || parsed.host.hasSuffix(".groq.com") {
            return false
        }
        return !isKnownChatOnlyNonAudioEndpoint(host: parsed.host, path: parsed.path)
    }

    static func normalizedHostAndPath(from baseURL: String) -> (host: String, path: String)? {
        var cleaned = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasSuffix("#") {
            cleaned.removeLast()
        }
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty,
              let components = URLComponents(string: cleaned),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return (host, components.path.lowercased())
    }

    static func isKnownChatOnlyNonAudioEndpoint(host: String, path: String) -> Bool {
        if incompatibleAudioChatOnlyHosts.contains(host) {
            return true
        }
        if host.hasSuffix(".deepseek.com") || host.hasSuffix(".openrouter.ai") || host.hasSuffix(".anthropic.com") {
            return true
        }
        if (host == "dashscope.aliyuncs.com" || host == "dashscope-intl.aliyuncs.com" || host.hasSuffix(".aliyuncs.com")),
           path.contains("compatible-mode") {
            return true
        }
        return false
    }

    @MainActor
    static func resolveAudioProvider(
        in providers: [ProviderConfig],
        preferredID: UUID?,
        capability: AudioCapabilityKind = .transcription
    ) -> ProviderConfig? {
        let eligible = providers.filter {
            !$0.usesChatGPTPlan && !$0.isDeleted && $0.isEnabled && ($0.protocolType == .openAICompatible || $0.protocolType == .openAIResponses) && $0.hasConfiguredChatAPI
        }
        if let preferredID {
            return eligible.first(where: { $0.id == preferredID })
        }
        let compatible = eligible.filter { provider in
            switch capability {
            case .speech:
                return supportsOpenAIAudioSpeech(baseURL: provider.baseURL)
            case .transcription:
                return supportsOpenAIAudioTranscriptions(baseURL: provider.baseURL)
            }
        }
        if let fullAudio = compatible.first(where: { supportsOpenAIAudioSpeech(baseURL: $0.baseURL) }) {
            return fullAudio
        }
        return compatible.first
    }
}
