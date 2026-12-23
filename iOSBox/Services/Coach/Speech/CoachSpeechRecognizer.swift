import AVFoundation
import Foundation
import Observation
import Speech
import FugueCore

@MainActor
@Observable
final class CoachSpeechRecognizer {
    typealias LiveUpdateHandler = @MainActor (_ transcript: String, _ segments: [(word: String, confidence: Float)], _ isFinal: Bool) -> Void

    private(set) var isRecording = false
    var speechError: String?

    @ObservationIgnored private var captureToken: UUID?
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private let audioSession: VoiceAudioSession

    @ObservationIgnored private var routeObserver: NotificationObserverToken?

    init(audioSession: VoiceAudioSession) {
        self.audioSession = audioSession
        routeObserver = NotificationObserverToken(name: AVAudioSession.routeChangeNotification, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor [weak self] in self?.stopRecording() }
        }
    }

    isolated deinit { stopRecording() }

    var isCaptureActive: Bool {
        isRecording || captureToken != nil
    }

    func startRecording(localeIdentifier: String, onLiveUpdate: @escaping LiveUpdateHandler) {
        if isCaptureActive { stopRecording() }
        speechError = nil
        let resolvedLocale = CoachTTSPlayer.speechLocaleIdentifier(for: localeIdentifier)
        let token = UUID()
        captureToken = token

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self, self.captureToken == token else { return }
                guard status == .authorized else {
                    self.speechError = String(localized: "请在系统设置中允许语音识别权限后再使用口语练习。")
                    self.stopRecording()
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        guard self.captureToken == token else { return }
                        if granted {
                            self.beginCaptureSession(localeIdentifier: resolvedLocale, token: token, onLiveUpdate: onLiveUpdate)
                        } else {
                            self.speechError = String(localized: "请在系统设置中允许麦克风权限后再使用口语练习。")
                            self.stopRecording()
                        }
                    }
                }
            }
        }
    }

    func stopRecording() {
        let token = captureToken
        captureToken = nil
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        isRecording = false
        if let token { audioSession.release(owner: token) }
    }

    /// Ends audio capture and gives `SFSpeechRecognizer` a brief window (~550ms) to deliver its
    /// final pass (which includes real per-segment confidence scores for `.fuzzy` detection) before cancelling.
    func stopRecordingGracefully(graceMilliseconds: Int = 550) async {
        guard let token = captureToken else { return }
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        recognitionRequest?.endAudio()
        isRecording = false
        let deadline = ContinuousClock.now + .milliseconds(max(100, graceMilliseconds))
        while captureToken == token && recognitionTask != nil && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if captureToken == token {
            stopRecording()
        }
    }

    private func beginCaptureSession(
        localeIdentifier: String,
        token: UUID,
        onLiveUpdate: @escaping LiveUpdateHandler
    ) {
        guard captureToken == token else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            speechError = String(localized: "当前设备暂不支持该语种语音识别，你也可以直接打字回答。")
            stopRecording()
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        } else if !AppCompliance.allowsAppleSpeechNetwork() {
            speechError = String(localized: "离线语音识别不可用。请在隐私设置中单独授权 Apple 联网语音识别，或使用键盘。")
            stopRecording()
            return
        }

        audioSession.activate(owner: token, exclusive: true, category: .record, mode: .measurement, options: [.allowBluetoothHFP]) { [weak self] error in
            guard let self, self.captureToken == token else { return }
            if let error {
                if !(error is CancellationError) { self.speechError = error.localizedDescription }
                self.stopRecording()
                return
            }
            self.startRecognition(recognizer, request: request, token: token, onLiveUpdate: onLiveUpdate)
        }
    }

    private func startRecognition(
        _ recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        token: UUID,
        onLiveUpdate: @escaping LiveUpdateHandler
    ) {
        guard !AppLockController.shared.effectiveIsLocked(),
              request.requiresOnDeviceRecognition || AppCompliance.allowsAppleSpeechNetwork() else {
            stopRecording()
            return
        }
        do {
            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                speechError = String(localized: "未检测到可用的麦克风输入通道。")
                stopRecording()
                return
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }

            audioEngine = engine
            recognitionRequest = request
            engine.prepare()
            try engine.start()
            isRecording = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.captureToken == token else { return }
                    if let result {
                        let pairs = result.bestTranscription.segments.map {
                            (word: $0.substring, confidence: $0.confidence)
                        }
                        onLiveUpdate(result.bestTranscription.formattedString, pairs, result.isFinal)
                        if result.isFinal, self.captureToken == token {
                            self.stopRecording()
                        }
                    } else if let error {
                        if (error as NSError).code != 216 {
                            self.speechError = error.localizedDescription
                        }
                        self.stopRecording()
                    }
                }
            }
        } catch {
            speechError = error.localizedDescription
            stopRecording()
        }
    }
}
