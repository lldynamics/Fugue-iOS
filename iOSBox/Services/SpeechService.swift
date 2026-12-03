import Foundation
import AVFoundation
import Speech
import NaturalLanguage
import Observation

@MainActor
@Observable
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = SpeechService()

    private(set) var speakingMessageID: UUID?
    private(set) var isRecording = false
    private(set) var isSynthesizingCloudSpeech = false
    var speechError: String?

    var isDictationActive: Bool {
        isRecording || dictationToken != nil
    }

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var activeUtteranceID: ObjectIdentifier?
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var activePlayerID: ObjectIdentifier?
    @ObservationIgnored private var cloudSpeechTask: Task<Void, Never>?
    @ObservationIgnored private var cloudChunkState: CloudChunkPlaybackState?
    @ObservationIgnored private var dictationToken: UUID?

    private final class CloudChunkPlaybackState {
        let messageID: UUID
        let personaID: UUID?
        let chunks: [String]
        let synthesizer: @Sendable (String) async throws -> Data
        var nextIndex: Int = 1
        var prefetchTask: Task<Data, Error>?

        init(
            messageID: UUID,
            personaID: UUID?,
            chunks: [String],
            synthesizer: @escaping @Sendable (String) async throws -> Data
        ) {
            self.messageID = messageID
            self.personaID = personaID
            self.chunks = chunks
            self.synthesizer = synthesizer
        }

        func cancel() {
            prefetchTask?.cancel()
            prefetchTask = nil
        }

        func startPrefetchIfNeeded() {
            guard prefetchTask == nil, nextIndex < chunks.count else { return }
            let text = chunks[nextIndex]
            let fn = synthesizer
            prefetchTask = Task { try await fn(text) }
        }
    }
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var activeRecordingHandler: ((String) -> Void)?
    @ObservationIgnored private var onSpeechFinished: (@MainActor () -> Void)?
    @ObservationIgnored private var interruptionObserver: NotificationObserverToken?
    @ObservationIgnored private var audioSessionToken: UUID?

    private override init() {
        super.init()
        synthesizer.delegate = self
        interruptionObserver = NotificationObserverToken(
            name: AVAudioSession.interruptionNotification,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                  type == .began else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.dictationToken != nil { self.stopDictation() }
                if self.speakingMessageID != nil { self.stopSpeaking() }
            }
        }
    }

    // MARK: - Text Cleaning for Speech

    nonisolated static func cleanForSpeech(_ markdown: String) -> String {
        var cleaned = markdown
        if let codeRe = try? NSRegularExpression(pattern: #"```[\s\S]*?```"#) {
            cleaned = codeRe.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: " " + String(localized: "代码片段。")
            )
        }
        if let linkRe = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#) {
            cleaned = linkRe.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: "$1"
            )
        }
        if let headingRe = try? NSRegularExpression(pattern: #"(?m)^#{1,6}\s+"#) {
            cleaned = headingRe.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: ""
            )
        }
        if let quoteRe = try? NSRegularExpression(pattern: #"(?m)^>\s*"#) {
            cleaned = quoteRe.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: ""
            )
        }
        if let urlRe = try? NSRegularExpression(pattern: #"https?://\S+"#) {
            cleaned = urlRe.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: ""
            )
        }
        cleaned = cleaned
            .replacingOccurrences(of: "$$", with: " ")
            .replacingOccurrences(of: "\\(", with: " ")
            .replacingOccurrences(of: "\\)", with: " ")
            .replacingOccurrences(of: "\\[", with: " ")
            .replacingOccurrences(of: "\\]", with: " ")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "$", with: "")
        return cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Text-to-Speech

    func toggleSpeaking(
        messageID: UUID,
        text: String,
        personaID: UUID? = nil,
        cloudSynthesizer: (@Sendable (String) async throws -> Data)? = nil,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        if speakingMessageID == messageID {
            stopSpeaking()
            return
        }
        if dictationToken != nil {
            stopDictation()
        }
        stopSpeaking()
        let cleaned = Self.cleanForSpeech(text)
        guard !cleaned.isEmpty else { return }
        onSpeechFinished = onFinished

        guard let cloudSynthesizer else {
            speakLocally(messageID: messageID, text: cleaned, personaID: personaID)
            return
        }

        let chunks = CloudSpeechSynthesizer.splitForStreaming(cleaned)
        guard let firstChunk = chunks.first else { return }
        speakingMessageID = messageID
        isSynthesizingCloudSpeech = true
        let state = CloudChunkPlaybackState(
            messageID: messageID,
            personaID: personaID,
            chunks: chunks,
            synthesizer: cloudSynthesizer
        )
        cloudChunkState = state
        cloudSpeechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let mp3Data = try await cloudSynthesizer(firstChunk)
                guard !Task.isCancelled, self.speakingMessageID == messageID, self.cloudChunkState === state else {
                    self.cloudSpeechTask = nil
                    self.isSynthesizingCloudSpeech = false
                    self.deactivateAudioSessionIfIdle()
                    return
                }
                state.startPrefetchIfNeeded()
                try self.playCloudChunkAudio(mp3Data, messageID: messageID, fallbackText: cleaned, personaID: personaID)
            } catch is CancellationError {
                self.cloudSpeechTask = nil
                self.isSynthesizingCloudSpeech = false
                self.deactivateAudioSessionIfIdle()
            } catch {
                self.cloudSpeechTask = nil
                self.isSynthesizingCloudSpeech = false
                guard !Task.isCancelled, self.speakingMessageID == messageID else {
                    self.deactivateAudioSessionIfIdle()
                    return
                }
                self.cloudChunkState?.cancel()
                self.cloudChunkState = nil
                self.audioPlayer = nil
                self.activePlayerID = nil
                self.speakLocally(messageID: messageID, text: cleaned, personaID: personaID)
            }
        }
    }

    private func playCloudChunkAudio(
        _ mp3Data: Data,
        messageID: UUID,
        fallbackText: String,
        personaID: UUID?
    ) throws {
        let player = try AVAudioPlayer(data: mp3Data)
        player.delegate = self
        let playerID = ObjectIdentifier(player)
        audioPlayer = player
        activePlayerID = playerID
        cloudSpeechTask = nil
        isSynthesizingCloudSpeech = false
        activateAudioSession(forRecording: false) { [weak self] err in
            guard let self,
                  self.activePlayerID == playerID,
                  self.speakingMessageID == messageID else { return }
            if err is CancellationError {
                self.stopSpeaking()
            } else if err != nil || !player.play() {
                self.audioPlayer?.stop()
                self.audioPlayer = nil
                self.activePlayerID = nil
                self.cloudChunkState?.cancel()
                self.cloudChunkState = nil
                self.speakLocally(messageID: messageID, text: fallbackText, personaID: personaID)
            }
        }
    }

    private func advanceCloudChunkIfNeeded() -> Bool {
        guard let state = cloudChunkState,
              state.messageID == speakingMessageID,
              state.nextIndex < state.chunks.count else {
            return false
        }
        let currentIndex = state.nextIndex
        let pendingTask = state.prefetchTask ?? Task { try await state.synthesizer(state.chunks[currentIndex]) }
        state.prefetchTask = nil
        state.nextIndex += 1
        isSynthesizingCloudSpeech = true
        let remainingFallback = state.chunks[currentIndex...].joined(separator: "\n")
        cloudSpeechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let mp3Data = try await pendingTask.value
                guard !Task.isCancelled, self.speakingMessageID == state.messageID, self.cloudChunkState === state else {
                    self.cloudSpeechTask = nil
                    self.isSynthesizingCloudSpeech = false
                    self.deactivateAudioSessionIfIdle()
                    return
                }
                state.startPrefetchIfNeeded()
                try self.playCloudChunkAudio(
                    mp3Data,
                    messageID: state.messageID,
                    fallbackText: remainingFallback,
                    personaID: state.personaID
                )
            } catch is CancellationError {
                self.cloudSpeechTask = nil
                self.isSynthesizingCloudSpeech = false
                self.deactivateAudioSessionIfIdle()
            } catch {
                self.cloudSpeechTask = nil
                self.isSynthesizingCloudSpeech = false
                guard !Task.isCancelled, self.speakingMessageID == state.messageID else {
                    self.deactivateAudioSessionIfIdle()
                    return
                }
                self.cloudChunkState?.cancel()
                self.cloudChunkState = nil
                self.speakLocally(messageID: state.messageID, text: remainingFallback, personaID: state.personaID)
            }
        }
        return true
    }

    private func speakLocally(messageID: UUID, text: String, personaID: UUID?) {
        let utterance = makeUtterance(text: text, personaID: personaID)
        activeUtteranceID = ObjectIdentifier(utterance)
        speakingMessageID = messageID
        activateAudioSession(forRecording: false) { [weak self] error in
            guard let self, self.activeUtteranceID == ObjectIdentifier(utterance) else { return }
            if error is CancellationError {
                self.stopSpeaking()
                return
            }
            self.synthesizer.speak(utterance)
        }
    }

    private func makeUtterance(text: String, personaID: UUID?) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = preferredVoice(for: text, personaID: personaID)
        if let personaID {
            let bucket = Self.personaVoiceBucket(for: personaID)
            let pitchOffsets: [Float] = [0.92, 1.0, 1.08, 0.96, 1.12, 1.04]
            let rateMultipliers: [Float] = [0.97, 1.02, 0.95, 1.05, 0.99, 1.03]
            utterance.pitchMultiplier = pitchOffsets[bucket % pitchOffsets.count]
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * rateMultipliers[bucket % rateMultipliers.count]
        } else {
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        }
        return utterance
    }

    func stopSpeaking(deactivateAudioSession: Bool = true) {
        let hadActiveSpeech = activeUtteranceID != nil
            || activePlayerID != nil
            || cloudSpeechTask != nil
            || speakingMessageID != nil
            || synthesizer.isSpeaking
            || (audioPlayer?.isPlaying == true)
        onSpeechFinished = nil
        cloudSpeechTask?.cancel()
        cloudSpeechTask = nil
        cloudChunkState?.cancel()
        cloudChunkState = nil
        isSynthesizingCloudSpeech = false
        activePlayerID = nil
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        activeUtteranceID = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        speakingMessageID = nil
        if deactivateAudioSession {
            deactivateAudioSessionIfIdle()
            if hadActiveSpeech {
                // `AVSpeechSynthesizer.stopSpeaking(at: .immediate)` unwinds asynchronously; schedule a
                // short follow-up check so background music is guaranteed to un-duck even if `didCancel`
                // races with `synthesizer.isSpeaking`.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    self?.deactivateAudioSessionIfIdle()
                }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == finishedID else { return }
            self.activePlayerID = nil
            self.audioPlayer = nil
            if flag && self.advanceCloudChunkIfNeeded() {
                return
            }
            self.cloudChunkState?.cancel()
            self.cloudChunkState = nil
            self.speakingMessageID = nil
            let callback = flag ? self.onSpeechFinished : nil
            self.onSpeechFinished = nil
            self.deactivateAudioSessionIfIdle()
            callback?()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let erroredID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == erroredID else { return }
            self.activePlayerID = nil
            self.audioPlayer = nil
            self.speakingMessageID = nil
            self.onSpeechFinished = nil
            self.deactivateAudioSessionIfIdle()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finishedID = ObjectIdentifier(utterance)
        Task { @MainActor in
            self.handleUtteranceEnded(finishedID, finishedNaturally: true)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let cancelledID = ObjectIdentifier(utterance)
        Task { @MainActor in
            self.handleUtteranceEnded(cancelledID, finishedNaturally: false)
        }
    }

    func handleUtteranceEnded(_ utteranceID: ObjectIdentifier, finishedNaturally: Bool = true) {
        if activeUtteranceID == utteranceID {
            activeUtteranceID = nil
            speakingMessageID = nil
            let callback = finishedNaturally ? onSpeechFinished : nil
            onSpeechFinished = nil
            deactivateAudioSessionIfIdle()
            callback?()
        } else if activeUtteranceID == nil {
            // Manual `stopSpeaking()` already cleared `activeUtteranceID`; now that the synthesizer
            // finished cancelling, release the ducked playback session so other apps' volume restores.
            deactivateAudioSessionIfIdle()
        }
    }

    private func preferredVoice(for text: String, personaID: UUID? = nil) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(240)))
        let langCode: String
        if let lang = recognizer.dominantLanguage {
            langCode = lang == .simplifiedChinese ? "zh-CN" : (lang == .traditionalChinese ? "zh-TW" : lang.rawValue)
        } else {
            langCode = Locale.current.identifier
        }

        let prefix = String(langCode.prefix(2)).lowercased()
        let matching = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(prefix)
        }
        if let personaID, matching.count > 1 {
            let sorted = matching.sorted {
                if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
                return $0.identifier < $1.identifier
            }
            let idx = Self.personaVoiceBucket(for: personaID) % sorted.count
            return sorted[idx]
        }

        if let best = matching
            .filter({ $0.language.lowercased() == langCode.lowercased() || $0.language.lowercased().hasPrefix(prefix) })
            .max(by: { lhs, rhs in
                let lhsExact = lhs.language.lowercased() == langCode.lowercased()
                let rhsExact = rhs.language.lowercased() == langCode.lowercased()
                if lhsExact != rhsExact { return !lhsExact && rhsExact }
                return lhs.quality.rawValue < rhs.quality.rawValue
            }) {
            return best
        }

        return AVSpeechSynthesisVoice(language: langCode) ?? AVSpeechSynthesisVoice(language: Locale.current.identifier)
    }

    nonisolated static func personaVoiceBucket(for id: UUID) -> Int {
        let bytes = id.uuidString.utf8
        var hash: UInt64 = 5381
        for b in bytes {
            hash = ((hash << 5) &+ hash) &+ UInt64(b)
        }
        return Int(hash % 6)
    }

    // Keep activate/deactivate in request order, including when a user rapidly switches
    // between speech and dictation. Audio hardware negotiation can block for hundreds of ms.
    private func activateAudioSession(forRecording: Bool, completion: @escaping @MainActor (Error?) -> Void) {
        let token = UUID()
        audioSessionToken = token
        VoiceAudioSession.shared.activate(owner: token,
                                          category: forRecording ? .record : .playback,
                                          mode: forRecording ? .measurement : .spokenAudio,
                                          options: forRecording ? [.allowBluetoothHFP] : [.duckOthers],
                                          completion: completion)
    }

    private func deactivateAudioSessionIfIdle() {
        guard let token = audioSessionToken,
              dictationToken == nil,
              !synthesizer.isSpeaking,
              activeUtteranceID == nil,
              activePlayerID == nil,
              cloudSpeechTask == nil else { return }
        audioSessionToken = nil
        VoiceAudioSession.shared.release(owner: token)
    }

    // MARK: - Speech-to-Text Dictation

    func startDictation(
        onTranscript: @escaping (String) -> Void
    ) {
        if isRecording || dictationToken != nil {
            stopDictation()
            return
        }
        speechError = nil
        let token = UUID()
        dictationToken = token
        activeRecordingHandler = onTranscript

        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor in
                guard let self, self.dictationToken == token else { return }
                guard authStatus == .authorized else {
                    self.speechError = String(localized: "请在系统设置中允许语音识别权限后再使用语音输入。")
                    self.stopDictation()
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        guard self.dictationToken == token else { return }
                        if granted {
                            self.beginAudioCapture()
                        } else {
                            self.speechError = String(localized: "请在系统设置中允许麦克风权限后再使用语音输入。")
                            self.stopDictation()
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    func stopDictationIfActive(deactivateAudioSession: Bool = true) -> Bool {
        guard isDictationActive else { return false }
        stopDictation(deactivateAudioSession: deactivateAudioSession)
        return true
    }

    func stopDictation(deactivateAudioSession: Bool = true) {
        dictationToken = nil
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        activeRecordingHandler = nil
        isRecording = false
        if deactivateAudioSession {
            deactivateAudioSessionIfIdle()
        }
    }

    func beginSimulatedDictationForTesting(onTranscript: @escaping (String) -> Void) {
        stopDictation()
        speechError = nil
        dictationToken = UUID()
        activeRecordingHandler = onTranscript
        isRecording = true
    }

    func emitSimulatedTranscriptForTesting(_ transcript: String, isFinal: Bool = false) {
        guard dictationToken != nil else { return }
        activeRecordingHandler?(transcript)
        if isFinal {
            stopDictation()
        }
    }

    private func beginAudioCapture() {
        stopSpeaking(deactivateAudioSession: false)
        guard let token = dictationToken else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable else {
            speechError = String(localized: "当前设备暂不支持语音识别。")
            stopDictation()
            return
        }
        activateAudioSession(forRecording: true) { [weak self] error in
            guard let self, self.dictationToken == token else { return }
            if let error {
                self.speechError = error.localizedDescription
                self.stopDictation()
                return
            }
            self.startRecognition(recognizer, token: token)
        }
    }

    private func startRecognition(_ recognizer: SFSpeechRecognizer, token: UUID) {
        guard !AppLockController.shared.effectiveIsLocked() else { stopDictation(); return }
        do {
            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            } else if !AppCompliance.allowsAppleSpeechNetwork() {
                speechError = String(localized: "离线语音识别不可用。请在隐私设置中单独授权 Apple 联网语音识别，或使用键盘。")
                stopDictation()
                return
            }

            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                speechError = String(localized: "当前设备暂不支持语音识别。")
                stopDictation()
                return
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            self.audioEngine = engine
            self.recognitionRequest = request
            engine.prepare()
            try engine.start()

            self.isRecording = true

            self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.dictationToken == token else { return }
                    if let result {
                        self.activeRecordingHandler?(result.bestTranscription.formattedString)
                        if result.isFinal {
                            self.stopDictation()
                        }
                    } else if let error {
                        if (error as NSError).code != 216 { // ignore user cancellation
                            self.speechError = error.localizedDescription
                        }
                        self.stopDictation()
                    }
                }
            }
        } catch {
            speechError = error.localizedDescription
            stopDictation()
        }
    }
}

/// All features configure the same system session. Only the latest requester can release it.
@MainActor
final class VoiceAudioSession {
    static let shared = VoiceAudioSession()
    private let queue = DispatchQueue(label: "com.iosbox.voice.audio-session", qos: .userInitiated)
    typealias Configuration = @Sendable (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions) throws -> Void
    private let configure: Configuration
    private let deactivate: @Sendable () -> Void
    private(set) var owner: UUID?

    init(configure: @escaping Configuration = { category, mode, options in
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(category, mode: mode, options: options)
        try session.setActive(true)
    }, deactivate: @escaping @Sendable () -> Void = {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }) {
        self.configure = configure
        self.deactivate = deactivate
    }

    func activate(owner: UUID, category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                  options: AVAudioSession.CategoryOptions = [], completion: @escaping @MainActor (Error?) -> Void) {
        activate(owner: owner, perform: { [configure] in
            try configure(category, mode, options)
        }, completion: completion)
    }

    func activate(owner: UUID, perform: @escaping @Sendable () throws -> Void,
                  completion: @escaping @MainActor (Error?) -> Void) {
        self.owner = owner
        queue.async {
            let error: Error?
            do {
                try perform()
                error = nil
            } catch let configurationError {
                error = configurationError
            }
            DispatchQueue.main.async {
                completion(self.owner == owner ? error : CancellationError())
            }
        }
    }

    func release(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        queue.async(execute: deactivate)
    }
}
