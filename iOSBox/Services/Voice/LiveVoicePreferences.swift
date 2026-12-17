import Foundation
import FugueLLM
import CryptoKit

struct LiveVoicePreferences: Equatable {
    var pace: RealtimePace = .natural
    var voice = ""
    var speed = 1.0
    var style = "default"

    static func voices(_ backend: RealtimeVoiceBackend) -> [String] {
        backend == .openAI ? ["marin", "cedar", "coral", "sage", "verse"] : ["Kore", "Puck", "Aoede", "Charon"]
    }

    static func key(subject: String, backend: RealtimeVoiceBackend) -> String {
        let hash = Data(SHA256.hash(data: Data(subject.utf8))).base64EncodedString()
        return "liveVoice.\(backend.rawValue).\(hash)"
    }

    static func load(_ key: String, defaults: UserDefaults = .standard) -> Self {
        .init(pace: defaults.string(forKey: key + ".pace").flatMap(RealtimePace.init) ?? .natural,
              voice: defaults.string(forKey: key + ".voice") ?? "",
              speed: defaults.object(forKey: key + ".speed") as? Double ?? 1,
              style: defaults.string(forKey: key + ".style") ?? "default")
    }

    func apply(to config: inout RealtimeSessionConfiguration, backend: RealtimeVoiceBackend) {
        config.pace = pace
        if Self.voices(backend).contains(voice) { config.voiceName = voice }
        var cues = [String]()
        if style == "conversational" {
            cues.append("Speak conversationally. Allow pauses and self-corrections. Keep each turn short unless asked for detail. When interrupted, follow the user's latest words.")
        }
        if speed == 0.85 || speed == 1.15 {
            if backend == .openAI { config.speed = speed }
            else { cues.append(speed < 1 ? "Speak slowly and clearly." : "Speak at a brisk pace.") }
        }
        if style == "warm" { cues.append("Use a warm, encouraging tone.") }
        if style == "concise" { cues.append("Be direct and concise. Lead with the answer.") }
        if !cues.isEmpty {
            config.instructions = ([config.instructions].compactMap { $0 } + cues).joined(separator: "\n")
        }
    }
}
