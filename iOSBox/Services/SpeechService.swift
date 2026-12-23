import Foundation
import AVFoundation
import Speech
import NaturalLanguage
import Observation
import FugueCore

enum SpeechPlaybackRate: Double, CaseIterable, Identifiable, Sendable {
    case slow = 0.75
    case normal = 1.0
    case fast = 1.25
    case faster = 1.5

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .slow: return "0.75×"
        case .normal: return "1.0×"
        case .fast: return "1.25×"
        case .faster: return "1.5×"
        }
    }

    var audioPlayerRate: Float { Float(rawValue) }

    func utteranceRate(base: Float) -> Float {
        let factor: Float = switch self {
        case .slow: 0.84
        case .normal: 1.0
        case .fast: 1.13
        case .faster: 1.26
        }
        return min(
            max(base * factor, AVSpeechUtteranceMinimumSpeechRate),
            min(0.72, AVSpeechUtteranceMaximumSpeechRate)
        )
    }

    var next: SpeechPlaybackRate {
        switch self {
        case .slow: return .normal
        case .normal: return .fast
        case .fast: return .faster
        case .faster: return .slow
        }
    }
}

@MainActor
@Observable
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = SpeechService()

    private static let playbackRateDefaultsKey = "iosbox.speech.playbackRate"

    private(set) var speakingMessageID: UUID?
    private(set) var speakingConversationID: UUID?
    private(set) var speakingPreviewText = ""
    private(set) var isPaused = false
    private(set) var isRecording = false
    private(set) var isSynthesizingCloudSpeech = false
    private(set) var playbackRate: SpeechPlaybackRate
    var speechError: String?

    var isDictationActive: Bool {
        isRecording || dictationToken != nil
    }

    private struct LocalSpeechState {
        let messageID: UUID
        let text: String
        let personaID: UUID?
        var spokenUTF16Offset: Int = 0
    }

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var activeUtteranceID: ObjectIdentifier?
    @ObservationIgnored private var localSpeechState: LocalSpeechState?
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
        var nextIndex = 0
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
    @ObservationIgnored private var dictationRouteObserver: NotificationObserverToken?
    @ObservationIgnored private var dictationEngineObserver: NotificationObserverToken?
    @ObservationIgnored private var audioSessionToken: UUID?
    @ObservationIgnored private var isPlaybackSessionActive = false

    private override init() {
        let storedRate = UserDefaults.standard.double(forKey: Self.playbackRateDefaultsKey)
        self.playbackRate = SpeechPlaybackRate(rawValue: storedRate) ?? .normal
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

    private nonisolated static let speechCodeRegex = try? NSRegularExpression(pattern: #"```[\s\S]*?```"#)
    private nonisolated static let speechLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#)
    private nonisolated static let speechHeadingRegex = try? NSRegularExpression(pattern: #"(?m)^#{1,6}\s+"#)
    private nonisolated static let speechQuoteRegex = try? NSRegularExpression(pattern: #"(?m)^>\s*"#)
    private nonisolated static let speechURLRegex = try? NSRegularExpression(pattern: #"https?://\S+"#)

    nonisolated static func cleanForSpeech(_ markdown: String) -> String {
        var cleaned = markdown
        let regexReplacements: [(NSRegularExpression?, String)] = [
            (speechCodeRegex, " " + String(localized: "代码片段。")),
            (speechLinkRegex, "$1"),
            (speechHeadingRegex, ""),
            (speechQuoteRegex, ""),
            (speechURLRegex, "")
        ]
        for (regex, template) in regexReplacements {
            if let regex {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    range: NSRange(cleaned.startIndex..., in: cleaned),
                    withTemplate: template
                )
            }
        }
        for (token, replacement) in [("$$", " "), ("\\(", " "), ("\\)", " "), ("\\[", " "), ("\\]", " "), ("`", ""), ("**", ""), ("__", ""), ("~~", ""), ("*", ""), ("$", "")] {
            cleaned = cleaned.replacingOccurrences(of: token, with: replacement)
        }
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
        conversationID: UUID? = nil,
        cloudSynthesizer: (@Sendable (String) async throws -> Data)? = nil,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        if speakingMessageID == messageID {
            stopSpeaking()
            return
        }
        guard canBeginSpeech() else { return }
        if dictationToken != nil {
            stopDictation()
        }
        stopSpeaking()
        let cleaned = Self.cleanForSpeech(text)
        guard !cleaned.isEmpty else { return }
        onSpeechFinished = onFinished
        speakingConversationID = conversationID
        speakingPreviewText = String(cleaned.prefix(90))
        isPaused = false

        guard let cloudSynthesizer else {
            speakLocally(messageID: messageID, text: cleaned, personaID: personaID)
            return
        }

        let chunks = CloudSpeechTextChunker.splitForStreaming(cleaned)
        guard !chunks.isEmpty else {
            speakingConversationID = nil
            speakingPreviewText = ""
            return
        }
        speakingMessageID = messageID
        let state = CloudChunkPlaybackState(
            messageID: messageID,
            personaID: personaID,
            chunks: chunks,
            synthesizer: cloudSynthesizer
        )
        cloudChunkState = state
        _ = advanceCloudChunkIfNeeded(firstFallback: cleaned)
    }

    func togglePauseSpeaking() {
        guard speakingMessageID != nil else { return }
        if isPaused {
            isPaused = false
            if let player = audioPlayer {
                player.rate = playbackRate.audioPlayerRate
                player.play()
                cloudChunkState?.startPrefetchIfNeeded()
            } else if synthesizer.isPaused {
                synthesizer.continueSpeaking()
            } else if let local = localSpeechState, activeUtteranceID == nil {
                restartLocalSpeechFromOffset(local)
            }
        } else {
            isPaused = true
            if let player = audioPlayer, player.isPlaying {
                player.pause()
            } else if synthesizer.isSpeaking {
                synthesizer.pauseSpeaking(at: .word)
            }
        }
    }

    func setPlaybackRate(_ rate: SpeechPlaybackRate) {
        guard playbackRate != rate else { return }
        playbackRate = rate
        UserDefaults.standard.set(rate.rawValue, forKey: Self.playbackRateDefaultsKey)
        if let player = audioPlayer {
            player.enableRate = true
            player.rate = rate.audioPlayerRate
        } else if let local = localSpeechState, speakingMessageID == local.messageID {
            restartLocalSpeechFromOffset(local)
        }
    }

    private func restartLocalSpeechFromOffset(_ state: LocalSpeechState) {
        let wasPaused = isPaused
        let remaining: String
        let nsText = state.text as NSString
        if state.spokenUTF16Offset > 0 && state.spokenUTF16Offset < nsText.length {
            remaining = nsText.substring(from: state.spokenUTF16Offset)
        } else {
            remaining = state.text
        }
        let trimmed = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeUtteranceID = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if wasPaused {
            localSpeechState = LocalSpeechState(
                messageID: state.messageID,
                text: trimmed,
                personaID: state.personaID,
                spokenUTF16Offset: 0
            )
            return
        }
        speakLocally(messageID: state.messageID, text: trimmed, personaID: state.personaID)
    }

    private func playCloudChunkAudio(
        _ mp3Data: Data, state: CloudChunkPlaybackState, fallbackText: @escaping @MainActor () -> String
    ) throws {
        let player = try AVAudioPlayer(data: mp3Data)
        player.delegate = self
        player.enableRate = true
        player.rate = playbackRate.audioPlayerRate
        let playerID = ObjectIdentifier(player)
        audioPlayer = player
        activePlayerID = playerID
        cloudSpeechTask = nil
        isSynthesizingCloudSpeech = false
        let startPlayback: @MainActor (Error?) -> Void = { [weak self] err in
            guard let self,
                  self.activePlayerID == playerID,
                  self.cloudChunkState === state else { return }
            if err is CancellationError {
                self.stopSpeaking()
            } else if err != nil {
                self.audioPlayer?.stop()
                self.audioPlayer = nil
                self.activePlayerID = nil
                state.cancel()
                self.cloudChunkState = nil
                self.speakLocally(messageID: state.messageID, text: fallbackText(), personaID: state.personaID)
            } else if self.isPaused {
                // Keep the loaded player ready until the user resumes.
                state.startPrefetchIfNeeded()
            } else if !player.play() {
                self.audioPlayer?.stop()
                self.audioPlayer = nil
                self.activePlayerID = nil
                state.cancel()
                self.cloudChunkState = nil
                self.speakLocally(messageID: state.messageID, text: fallbackText(), personaID: state.personaID)
            } else {
                state.startPrefetchIfNeeded()
            }
        }
        if isPlaybackSessionActive, let audioSessionToken, VoiceAudioSession.shared.owner == audioSessionToken {
            startPlayback(nil)
        } else {
            activateAudioSession(forRecording: false, completion: startPlayback)
        }
    }

    private func advanceCloudChunkIfNeeded(firstFallback: String? = nil) -> Bool {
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
        let fallbackText: @MainActor () -> String = { firstFallback ?? state.chunks[currentIndex...].joined(separator: "\n") }
        cloudSpeechTask = Task { @MainActor [weak self] in
            guard let self else {
                pendingTask.cancel()
                return
            }
            do {
                let mp3Data = try await withTaskCancellationHandler {
                    try await pendingTask.value
                } onCancel: {
                    pendingTask.cancel()
                }
                guard self.cloudChunkState === state, !Task.isCancelled else { return }
                try self.playCloudChunkAudio(mp3Data, state: state, fallbackText: fallbackText)
            } catch {
                guard self.cloudChunkState === state else { return }
                if error is CancellationError || Task.isCancelled {
                    self.stopSpeaking()
                    return
                }
                state.cancel()
                self.cloudChunkState = nil
                self.cloudSpeechTask = nil
                self.isSynthesizingCloudSpeech = false
                self.speakLocally(messageID: state.messageID, text: fallbackText(), personaID: state.personaID)
            }
        }
        return true
    }

    private func speakLocally(messageID: UUID, text: String, personaID: UUID?) {
        let utterance = makeUtterance(text: text, personaID: personaID)
        activeUtteranceID = ObjectIdentifier(utterance)
        localSpeechState = LocalSpeechState(messageID: messageID, text: text, personaID: personaID)
        speakingMessageID = messageID
        if speakingPreviewText.isEmpty {
            speakingPreviewText = String(text.prefix(90))
        }
        activateAudioSession(forRecording: false) { [weak self] error in
            guard let self, self.activeUtteranceID == ObjectIdentifier(utterance) else { return }
            if let error {
                self.stopSpeaking()
                if !(error is CancellationError) { self.speechError = error.localizedDescription }
                return
            }
            if !self.isPaused {
                self.synthesizer.speak(utterance)
            } else {
                self.activeUtteranceID = nil
            }
        }
    }

    private func makeUtterance(text: String, personaID: UUID?) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = preferredVoice(for: text, personaID: personaID)
        let baseRate: Float
        if let personaID {
            let bucket = Self.personaVoiceBucket(for: personaID)
            let pitchOffsets: [Float] = [0.92, 1.0, 1.08, 0.96, 1.12, 1.04]
            let rateMultipliers: [Float] = [0.97, 1.02, 0.95, 1.05, 0.99, 1.03]
            utterance.pitchMultiplier = pitchOffsets[bucket % pitchOffsets.count]
            baseRate = AVSpeechUtteranceDefaultSpeechRate * rateMultipliers[bucket % rateMultipliers.count]
        } else {
            baseRate = AVSpeechUtteranceDefaultSpeechRate
        }
        utterance.rate = playbackRate.utteranceRate(base: baseRate)
        return utterance
    }

    func stopSpeaking(deactivateAudioSession: Bool = true) {
        let hadActiveSpeech = activeUtteranceID != nil
            || activePlayerID != nil
            || cloudSpeechTask != nil
            || speakingMessageID != nil
            || synthesizer.isSpeaking
            || synthesizer.isPaused
            || (audioPlayer?.isPlaying == true)
        onSpeechFinished = nil
        cloudSpeechTask?.cancel()
        cloudSpeechTask = nil
        cloudChunkState?.cancel()
        cloudChunkState = nil
        isSynthesizingCloudSpeech = false
        isPaused = false
        localSpeechState = nil
        activePlayerID = nil
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        activeUtteranceID = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        speakingMessageID = nil
        speakingConversationID = nil
        speakingPreviewText = ""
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
            self.speakingConversationID = nil
            self.speakingPreviewText = ""
            self.isPaused = false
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
            self.stopSpeaking()
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let utteranceID = ObjectIdentifier(utterance)
        let offset = characterRange.location
        Task { @MainActor [weak self] in
            guard let self, self.activeUtteranceID == utteranceID else { return }
            self.localSpeechState?.spokenUTF16Offset = offset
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
            localSpeechState = nil
            speakingMessageID = nil
            speakingConversationID = nil
            speakingPreviewText = ""
            isPaused = false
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
        let token = audioSessionToken ?? UUID()
        audioSessionToken = token
        isPlaybackSessionActive = false
        VoiceAudioSession.shared.activate(owner: token, exclusive: true,
                                          category: forRecording ? .record : .playback,
                                          mode: forRecording ? .measurement : .spokenAudio,
                                          options: forRecording ? [.allowBluetoothHFP] : [.duckOthers]) { [weak self] error in
            if let self, self.audioSessionToken == token, error == nil, !forRecording {
                self.isPlaybackSessionActive = true
            }
            completion(error)
        }
    }

    private func deactivateAudioSessionIfIdle() {
        guard let token = audioSessionToken,
              dictationToken == nil,
              !synthesizer.isSpeaking,
              activeUtteranceID == nil,
              activePlayerID == nil,
              cloudSpeechTask == nil else { return }
        audioSessionToken = nil
        isPlaybackSessionActive = false
        VoiceAudioSession.shared.release(owner: token)
    }

    private func canBeginSpeech() -> Bool {
        guard !LiveVoiceRegistry.shared.hasRunningCall, VoiceAudioSession.shared.canClaimExclusively(audioSessionToken) else {
            speechError = VoiceAudioSession.busyError.localizedDescription
            return false
        }
        return true
    }

    // MARK: - Speech-to-Text Dictation

    func startDictation(
        onTranscript: @escaping (String) -> Void
    ) {
        if isRecording || dictationToken != nil {
            stopDictation()
            return
        }
        guard canBeginSpeech() else { return }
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
        dictationRouteObserver?.invalidate()
        dictationRouteObserver = nil
        dictationEngineObserver?.invalidate()
        dictationEngineObserver = nil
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

    #if DEBUG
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

    #endif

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
            dictationRouteObserver = NotificationObserverToken(
                name: AVAudioSession.routeChangeNotification,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.dictationToken == token else { return }
                    self.stopDictation()
                }
            }
            dictationEngineObserver = NotificationObserverToken(
                name: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.dictationToken == token else { return }
                    self.stopDictation()
                }
            }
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
                            return
                        }
                    }
                    if let error {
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
    static var busyError: NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(AVAudioSession.ErrorCode.isBusy.rawValue))
    }
    private let queue = DispatchQueue(label: "com.iosbox.voice.audio-session", qos: .userInitiated)
    typealias Configuration = @Sendable (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions) throws -> Void
    private let configure: Configuration
    private let deactivate: @Sendable () -> Void
    private(set) var owner: UUID?
    private var exclusiveOwner: UUID?
    private var activationID: UUID?

    func canClaimExclusively(_ token: UUID?) -> Bool {
        owner == nil || owner == token
    }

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

    func activate(owner: UUID, exclusive: Bool = false, category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                  options: AVAudioSession.CategoryOptions = [], completion: @escaping @MainActor (Error?) -> Void) {
        activate(owner: owner, exclusive: exclusive, perform: { [configure] in
            try configure(category, mode, options)
        }, completion: completion)
    }

    func activate(owner: UUID, exclusive: Bool = false, perform: @escaping @Sendable () throws -> Void,
                  completion: @escaping @MainActor (Error?) -> Void) {
        // Calls and dictation/playback are exclusive. Cancellable previews may replace each other.
        guard self.owner == nil || self.owner == owner || (!exclusive && exclusiveOwner == nil) else {
            completion(Self.busyError)
            return
        }
        let attempt = UUID()
        activationID = attempt
        self.owner = owner
        if exclusive { exclusiveOwner = owner }
        queue.async {
            let error: Error?
            do {
                try perform()
                error = nil
            } catch let configurationError {
                error = configurationError
            }
            DispatchQueue.main.async {
                guard self.owner == owner, self.activationID == attempt else {
                    completion(CancellationError())
                    return
                }
                if error != nil { self.release(owner: owner) }
                completion(error)
            }
        }
    }

    func release(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        exclusiveOwner = nil
        activationID = nil
        queue.async(execute: deactivate)
    }
}
