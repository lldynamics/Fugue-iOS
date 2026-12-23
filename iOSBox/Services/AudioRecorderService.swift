import AVFoundation
import Foundation
import Observation
import FugueCore

enum AudioMeteringNormalizer {
    static let maxSamples = 36

    static func normalize(decibels: Float) -> Float {
        guard decibels.isFinite, decibels > -55 else { return 0.08 }
        guard decibels < 0 else { return 1.0 }
        return 0.08 + ((decibels + 55) / 55) * 0.92
    }

    static func appendSample(_ sample: Float, to history: [Float], capacity: Int = maxSamples) -> [Float] {
        var next = history
        next.append(min(max(sample, 0.08), 1.0))
        if next.count > capacity {
            next.removeFirst(next.count - capacity)
        }
        return next
    }
}

@MainActor
@Observable
final class AudioRecorderService: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    private struct WeakRecorder { weak var value: AudioRecorderService? }
    private static var registered: [WeakRecorder] = []

    static func pauseAllForPrivacyLock() {
        registered.removeAll { $0.value == nil }
        for entry in registered { entry.value?.pauseForPrivacyLock() }
    }

    private(set) var isRecording = false
    private(set) var isPaused = false
    private(set) var elapsedSeconds = 0
    private(set) var levelHistory: [Float] = []
    private(set) var isPlayingPreview = false
    var errorMessage: String?

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var currentFileURL: URL?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var activeSubticks = 0
    @ObservationIgnored private var startToken: UUID?
    @ObservationIgnored private var previewToken: UUID?
    @ObservationIgnored private var resetObserver: NotificationObserverToken?
    @ObservationIgnored private var mediaWasReset = false
    @ObservationIgnored private var interruptionObserver: NotificationObserverToken?

    @ObservationIgnored private let audioSession: VoiceAudioSession

    override convenience init() {
        self.init(audioSession: .shared)
    }

    init(audioSession: VoiceAudioSession) {
        self.audioSession = audioSession
        super.init()
        Self.registered.removeAll { $0.value == nil }
        Self.registered.append(WeakRecorder(value: self))
        resetObserver = NotificationObserverToken(name: AVAudioSession.mediaServicesWereResetNotification, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopPreviewPlayback()
                if self.isRecording {
                    // An invalidated recorder cannot safely append to its encoded file. Keep it available for Stop.
                    self.mediaWasReset = true
                    self.isPaused = true
                    self.errorMessage = String(localized: "录音编码失败。")
                } else if self.startToken != nil {
                    self.cancelAndDelete()
                }
            }
        }
        interruptionObserver = NotificationObserverToken(
            name: AVAudioSession.interruptionNotification,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: typeRaw) == .began else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isRecording && !self.isPaused {
                    self.pauseRecording()
                }
                if !self.isRecording, self.startToken != nil { self.cancelAndDelete() }
                self.stopPreviewPlayback()
            }
        }
    }

    isolated deinit {
        cancelAndDelete()
    }

    func startRecording() {
        guard !AppLockController.shared.effectiveIsLocked(), !isRecording, startToken == nil else { return }
        errorMessage = nil
        stopPreviewPlayback()
        SpeechService.shared.stopDictation()
        SpeechService.shared.stopSpeaking()
        let token = UUID()
        startToken = token

        Task { @MainActor [weak self] in
            guard let self, self.startToken == token else { return }
            let granted = await AVAudioApplication.requestRecordPermission()
            guard self.startToken == token else { return }
            guard !AppLockController.shared.effectiveIsLocked() else { self.pauseForPrivacyLock(); return }
            guard granted else {
                self.startToken = nil
                self.errorMessage = String(localized: "请在系统设置中允许麦克风权限后再录音。")
                return
            }
            let session = self.audioSession
            session.activate(owner: token, category: .playAndRecord, mode: .default,
                             options: [.defaultToSpeaker, .allowBluetoothHFP]) { [weak self] error in
                guard let self, self.startToken == token else {
                    session.release(owner: token)
                    return
                }
                guard !AppLockController.shared.effectiveIsLocked() else { self.pauseForPrivacyLock(); return }
                if let error {
                    self.cancelAndDelete()
                    if !(error is CancellationError) { self.errorMessage = error.localizedDescription }
                    return
                }
                self.beginRecorder()
            }
        }
    }

    func pauseRecording() {
        guard isRecording, !isPaused, let activeRecorder = recorder else { return }
        activeRecorder.pause()
        isPaused = true
    }

    func resumeRecording() {
        guard !AppLockController.shared.effectiveIsLocked(), isRecording, isPaused, let activeRecorder = recorder else { return }
        guard !mediaWasReset, let token = startToken else { return }
        audioSession.activate(owner: token, category: .playAndRecord, mode: .default,
                              options: [.defaultToSpeaker, .allowBluetoothHFP]) { [weak self] error in
            guard let self, self.startToken == token, self.recorder === activeRecorder, self.isPaused,
                  !self.mediaWasReset, !AppLockController.shared.effectiveIsLocked() else { return }
            if let error { self.errorMessage = error.localizedDescription; return }
            if activeRecorder.record() { self.isPaused = false }
            else { self.errorMessage = String(localized: "无法启动音频录制。") }
        }
    }

    func togglePreviewPlayback(url: URL? = nil, data: Data? = nil) {
        if previewToken != nil {
            stopPreviewPlayback()
            return
        }
        guard !AppLockController.shared.effectiveIsLocked(), startToken == nil, url != nil || data != nil else { return }
        let token = UUID()
        previewToken = token
        errorMessage = nil
        audioSession.activate(owner: token, category: .playback, mode: .default) { [weak self, audioSession] error in
            guard let self, self.previewToken == token else {
                audioSession.release(owner: token)
                return
            }
            guard !AppLockController.shared.effectiveIsLocked() else { self.pauseForPrivacyLock(); return }
            do {
                if let error { throw error }
                let created: AVAudioPlayer
                if let url {
                    created = try AVAudioPlayer(contentsOf: url)
                } else if let data {
                    created = try AVAudioPlayer(data: data)
                } else {
                    return
                }
                created.delegate = self
                guard created.prepareToPlay(), created.play() else {
                    throw LLMError.apiError(String(localized: "无法播放当前音频预览。"))
                }
                self.player = created
                self.isPlayingPreview = true
            } catch {
                self.stopPreviewPlayback()
                if !(error is CancellationError) { self.errorMessage = error.localizedDescription }
            }
        }
    }

    func stopPreviewPlayback() {
        player?.stop()
        player = nil
        isPlayingPreview = false
        if let token = previewToken {
            previewToken = nil
            audioSession.release(owner: token)
        }
    }

    func pauseForPrivacyLock() {
        if isRecording { pauseRecording() }
        else { releaseRecordingSession() }
        stopPreviewPlayback()
    }

    private static var recordingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("fugue-audio", isDirectory: true)
    }

    private func beginRecorder() {
        cleanupStaleAudioFiles()
        let dir = Self.recordingDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: dir.path
            )
        } catch {
            releaseRecordingSession()
            errorMessage = error.localizedDescription
            return
        }

        let fileURL = dir.appendingPathComponent("voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            AVEncoderBitRateKey: 64_000
        ]

        do {
            let created = try AVAudioRecorder(url: fileURL, settings: settings)
            created.delegate = self
            created.isMeteringEnabled = true
            guard created.prepareToRecord(), created.record() else {
                throw LLMError.apiError(String(localized: "无法启动音频录制。"))
            }
            self.mediaWasReset = false
            self.recorder = created
            self.currentFileURL = fileURL
            self.elapsedSeconds = 0
            self.activeSubticks = 0
            self.levelHistory = []
            self.isPaused = false
            self.isRecording = true

            self.timerTask?.cancel()
            self.timerTask = Task { @MainActor [weak self] in
                while let self, self.isRecording, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    if AppLockController.shared.effectiveIsLocked() { self.pauseForPrivacyLock() }
                    if !Task.isCancelled && self.isRecording && !self.isPaused {
                        self.sampleMeterAndTick()
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            releaseRecordingSession()
            errorMessage = error.localizedDescription
        }
    }

    private func sampleMeterAndTick() {
        if let activeRecorder = recorder {
            activeRecorder.updateMeters()
            let sample = AudioMeteringNormalizer.normalize(decibels: activeRecorder.averagePower(forChannel: 0))
            levelHistory = AudioMeteringNormalizer.appendSample(sample, to: levelHistory)
        }
        activeSubticks += 1
        if activeSubticks >= 10 {
            activeSubticks = 0
            elapsedSeconds += 1
        }
    }

    private func releaseRecordingSession() {
        guard let token = startToken else { return }
        startToken = nil
        audioSession.release(owner: token)
    }

    private func finishRecordingSession(clearMetrics: Bool) -> (hadRecorder: Bool, url: URL?) {
        defer { releaseRecordingSession() }
        timerTask?.cancel()
        timerTask = nil
        let activeRecorder = recorder
        let url = currentFileURL
        activeRecorder?.stop()
        recorder = nil
        currentFileURL = nil
        isRecording = false
        isPaused = false
        activeSubticks = 0
        if clearMetrics {
            elapsedSeconds = 0
            levelHistory = []
        }
        return (activeRecorder != nil, url)
    }

    func stopRecording() -> URL? {
        let (hadRecorder, url) = finishRecordingSession(clearMetrics: false)
        guard hadRecorder else { return nil }

        guard let url,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else {
            if let url { try? FileManager.default.removeItem(at: url) }
            errorMessage = String(localized: "录音时间太短，未录到有效声音。")
            return nil
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        return url
    }

    func cancelAndDelete() {
        let (_, url) = finishRecordingSession(clearMetrics: true)
        if let url { try? FileManager.default.removeItem(at: url) }
        stopPreviewPlayback()
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let id = ObjectIdentifier(recorder)
        let message = error?.localizedDescription ?? String(localized: "录音编码失败。")
        Task { @MainActor [weak self] in
            guard let self, self.recorder.map(ObjectIdentifier.init) == id else { return }
            self.errorMessage = message
            self.cancelAndDelete()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishPreview(for: player)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finishPreview(for: player, errorMessage: error?.localizedDescription ?? String(localized: "音频播放失败。"))
    }

    private nonisolated func finishPreview(for player: AVAudioPlayer, errorMessage: String? = nil) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == id else { return }
            if let errorMessage { self.errorMessage = errorMessage }
            self.stopPreviewPlayback()
        }
    }

    private func cleanupStaleAudioFiles() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: Self.recordingDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        let cutoff = Date().addingTimeInterval(-2 * 3600)
        for file in entries {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
