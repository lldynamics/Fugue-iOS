import Foundation
import Speech
import FugueCore

enum LocalSpeechTranscriber {
    private static let extTrimChars = CharacterSet(charactersIn: ". ")

    static func resolvedLocale(for languageCode: String?) -> Locale {
        let raw = (languageCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            if let preferred = Locale.preferredLanguages.first?.lowercased(), preferred.hasPrefix("zh") {
                return Locale(identifier: preferred.contains("hant") || preferred.contains("tw") || preferred.contains("hk") ? "zh-TW" : "zh-CN")
            }
            return Locale.current
        }
        let normalized = raw.replacingOccurrences(of: "_", with: "-").lowercased()
        switch normalized {
        case "zh", "zh-cn", "zh-hans": return Locale(identifier: "zh-CN")
        case "zh-tw", "zh-hant": return Locale(identifier: "zh-TW")
        case "zh-hk": return Locale(identifier: "zh-HK")
        case "en", "en-us": return Locale(identifier: "en-US")
        case "ja", "ja-jp": return Locale(identifier: "ja-JP")
        case "ko", "ko-kr": return Locale(identifier: "ko-KR")
        default: return Locale(identifier: raw.replacingOccurrences(of: "_", with: "-"))
        }
    }

    static func transcribe(audioData: Data, fileExtension: String, languageCode: String? = nil) async throws -> String {
        guard !audioData.isEmpty else {
            throw LLMError.apiError(String(localized: "音频数据为空，无法进行本地识别。"))
        }
        guard await requestAuthorizationStatus() == .authorized else {
            throw LLMError.apiError(String(localized: "请在系统设置中允许“语音识别”权限，或切换到 Whisper 云端接口。"))
        }

        let sanitizedExt = fileExtension.trimmingCharacters(in: extTrimChars).lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let ext = sanitizedExt.isEmpty ? "m4a" : String(sanitizedExt.prefix(8))
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-local-asr-\(UUID().uuidString).\(ext)")
        try audioData.write(to: tempURL, options: [.atomic, .completeFileProtection])
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let locale = resolvedLocale(for: languageCode)
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
            throw LLMError.apiError(String(localized: "当前系统暂不支持所选语言的本地语音识别。"))
        }
        guard recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw LLMError.apiError(String(localized: "系统语音识别服务当前不可用，请稍后重试或改用 Whisper 接口。"))
        }

        let request = SFSpeechURLRecognitionRequest(url: tempURL)
        configureRecognitionRequest(request, supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition)

        let session = RecognitionSessionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                session.install(continuation: continuation) {
                    recognizer.recognitionTask(with: request) { result, error in
                        if let result {
                            let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                            session.recordPartial(text)
                            if result.isFinal {
                                session.resume(with: text.isEmpty ? .failure(LLMError.apiError(String(localized: "未识别出有效语音内容。"))) : .success(text))
                                return
                            }
                        }
                        if let error {
                            let partial = session.latestPartial()
                            session.resume(with: partial.isEmpty ? .failure(error) : .success(partial))
                        }
                    }
                }
            }
        } onCancel: { session.cancel() }
    }

    static func configureRecognitionRequest(_ request: SFSpeechURLRecognitionRequest, supportsOnDeviceRecognition: Bool) {
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        if supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
    }

    private static func requestAuthorizationStatus() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }
}

private final class RecognitionSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var task: SFSpeechRecognitionTask?
    private var bestPartial = ""
    private var isCancelled = false

    func install(continuation: CheckedContinuation<String, Error>, makeTask: () -> SFSpeechRecognitionTask) {
        let cancelled: Bool = lock.withLock {
            guard !isCancelled else { return true }
            self.continuation = continuation
            return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()); return }
        let created = makeTask()
        let cancelAfter = lock.withLock { () -> Bool in task = created; return isCancelled }
        if cancelAfter { created.cancel() }
    }

    func recordPartial(_ text: String) {
        guard !text.isEmpty else { return }
        lock.withLock { bestPartial = text }
    }

    func latestPartial() -> String { lock.withLock { bestPartial } }

    func resume(with result: Result<String, Error>) {
        let cont = lock.withLock { () -> CheckedContinuation<String, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(with: result)
    }

    func cancel() {
        let (currentTask, cont) = lock.withLock { () -> (SFSpeechRecognitionTask?, CheckedContinuation<String, Error>?) in
            isCancelled = true
            let c = continuation
            continuation = nil
            return (task, c)
        }
        currentTask?.cancel()
        cont?.resume(throwing: CancellationError())
    }
}
