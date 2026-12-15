import AVFAudio
import Foundation
import FugueCore

/// Parses OpenAI/Whisper JSON and plain-text transcription responses along with optional
/// duration and token/seconds metering metadata.
enum AudioTranscriptionResponseParser {
    static func parseText(data: Data, contentType: String? = nil) throws -> String {
        try parsePayload(data: data, contentType: contentType).text
    }

    static func parsePayload(data: Data, contentType: String? = nil) throws -> AudioTranscriptionPayload {
        guard let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            throw LLMError.emptyResponse
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errDict = json["error"] as? [String: Any],
               let msg = (errDict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msg.isEmpty {
                throw LLMError.apiError(msg)
            }
            if let errStr = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !errStr.isEmpty {
                throw LLMError.apiError(errStr)
            }
            let rawDuration = (json["duration"] as? NSNumber)?.doubleValue
                ?? ((json["data"] as? [String: Any])?["duration"] as? NSNumber)?.doubleValue
            let validDuration = (rawDuration.map { $0.isFinite && $0 > 0 && $0 <= 86_400 } == true) ? rawDuration : nil
            let usage = AudioTranscriptionUsageSnapshot(
                raw: (json["usage"] as? [String: Any]) ?? ((json["data"] as? [String: Any])?["usage"] as? [String: Any])
            )
            if let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return AudioTranscriptionPayload(text: text, durationSeconds: validDuration, usage: usage)
            }
            if let nested = json["data"] as? [String: Any],
               let text = (nested["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return AudioTranscriptionPayload(text: text, durationSeconds: validDuration, usage: usage)
            }
            throw LLMError.emptyResponse
        }
        if contentType?.lowercased().contains("application/json") == true {
            throw LLMError.emptyResponse
        }
        return AudioTranscriptionPayload(text: raw, durationSeconds: nil, usage: nil)
    }

    static func measureAudioDurationSeconds(_ data: Data) -> Double? {
        guard let player = try? AVAudioPlayer(data: data),
              player.duration.isFinite, player.duration > 0, player.duration <= 86_400 else {
            return nil
        }
        return player.duration
    }
}
