import Foundation
import FugueCore

/// Safe filename/MIME sanitization, bounded security-scoped file reading, and multipart/form-data
/// body encoding for Whisper-compatible transcription uploads.
enum AudioMultipartCodec {
    static let maxAudioBytes = 25 * 1024 * 1024

    static func sanitizeFileName(_ raw: String) -> String {
        let tail = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = ""
        cleaned.reserveCapacity(trimmed.count)
        let forbidden: Set<Character> = ["\"", "'", ";", "/", "\\"]
        for ch in trimmed {
            if let ascii = ch.asciiValue {
                if ascii >= 0x20 && ascii < 0x7F && !forbidden.contains(ch) {
                    cleaned.append(ch)
                } else {
                    cleaned.append("_")
                }
            } else if !ch.isNewline {
                cleaned.append(ch)
            } else {
                cleaned.append("_")
            }
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "recording.m4a"
        }
        return String(cleaned.prefix(120))
    }

    static func mimeType(forFileName fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "m4a", "mp4", "m4b": return "audio/mp4"
        case "mp3", "mpga", "mpeg": return "audio/mpeg"
        case "wav", "wave": return "audio/wav"
        case "webm": return "audio/webm"
        case "ogg", "oga", "opus": return "audio/ogg"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        default: return "audio/mp4"
        }
    }

    static func readBoundedAudioData(from url: URL, maxBytes: Int = maxAudioBytes) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw AttachmentError.unsupportedBinary
        }
        if let size = values.fileSize, size > maxBytes {
            throw LLMError.apiError(String(localized: "音频文件超过 25 MB 上限，请剪辑后分段转写。"))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard !data.isEmpty else {
            throw LLMError.apiError(String(localized: "音频文件为空，无法转写。"))
        }
        guard data.count <= maxBytes else {
            throw LLMError.apiError(String(localized: "音频文件超过 25 MB 上限，请剪辑后分段转写。"))
        }
        return data
    }

    static func buildMultipartBody(
        boundary: String,
        fileName: String,
        mimeType: String,
        audioData: Data,
        model: String,
        language: String
    ) -> Data {
        let safeFileName = sanitizeFileName(fileName)
        let sanitizedMime = mimeType.filter { ch in
            guard let ascii = ch.asciiValue else { return false }
            return ascii >= 0x20 && ascii < 0x7F && ch != "\"" && ch != ";"
        }.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMime = sanitizedMime.isEmpty ? Self.mimeType(forFileName: safeFileName) : sanitizedMime
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = cleanModel.isEmpty ? "whisper-1" : cleanModel
        let cleanLang = language.trimmingCharacters(in: .whitespacesAndNewlines)

        var body = Data()
        func appendString(_ s: String) {
            body.append(Data(s.utf8))
        }

        appendString("--\(boundary)\r\n")
        appendString("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFileName)\"\r\n")
        appendString("Content-Type: \(effectiveMime)\r\n\r\n")
        body.append(audioData)
        appendString("\r\n")

        func appendField(name: String, value: String) {
            appendString("--\(boundary)\r\n")
            appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            appendString("\(value)\r\n")
        }

        appendField(name: "model", value: effectiveModel)
        appendField(name: "response_format", value: "json")
        if !cleanLang.isEmpty {
            appendField(name: "language", value: cleanLang)
        }
        appendString("--\(boundary)--\r\n")
        return body
    }
}
