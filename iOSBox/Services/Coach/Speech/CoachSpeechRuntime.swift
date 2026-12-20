import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class CoachSpeechRuntime {
    static let shared = CoachSpeechRuntime(audioSession: .shared)

    let cache: CoachTTSAudioCache
    let player: CoachTTSPlayer
    let recognizer: CoachSpeechRecognizer

    @ObservationIgnored private var interruptionObserver: NotificationObserverToken?

    init(
        audioSession: VoiceAudioSession,
        cacheDirectory: URL = CoachTTSAudioCache.defaultDirectory,
        selectVoice: @escaping @MainActor (String) -> AVSpeechSynthesisVoice? = CoachTTSPlayer.bestVoice(forLocaleIdentifier:)
    ) {
        let cache = CoachTTSAudioCache(directory: cacheDirectory)
        self.cache = cache
        self.player = CoachTTSPlayer(audioSession: audioSession, cache: cache, selectVoice: selectVoice)
        self.recognizer = CoachSpeechRecognizer(audioSession: audioSession)
        self.interruptionObserver = NotificationObserverToken(
            name: AVAudioSession.interruptionNotification,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: typeRaw) == .began else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.recognizer.isCaptureActive {
                    self.recognizer.stopRecording()
                }
                if self.player.isSpeaking || self.player.isSynthesizingCloudSpeech {
                    self.player.stopSpeaking()
                }
            }
        }
    }

    isolated deinit {
        // An owner may disappear while an asynchronous activation is still queued.
        // Release only the tokens owned by this runtime.
        player.stopSpeaking()
        recognizer.stopRecording()
    }

    var isSpeaking: Bool { player.isSpeaking }
    var isSynthesizingCloudSpeech: Bool { player.isSynthesizingCloudSpeech }
    var isRecording: Bool { recognizer.isRecording }
    var isCaptureActive: Bool { recognizer.isCaptureActive }

    var speechError: String? {
        get { recognizer.speechError ?? player.speechError }
        set {
            player.speechError = newValue
            recognizer.speechError = newValue
        }
    }

    // MARK: - Cache & Locale Helpers

    nonisolated static func cacheKey(baseURL: String, model: String, voice: String, text: String) -> String {
        CoachTTSAudioCache.cacheKey(baseURL: baseURL, model: model, voice: voice, text: text)
    }

    nonisolated static func speechLocaleIdentifier(for languageOrLocale: String) -> String {
        CoachTTSPlayer.speechLocaleIdentifier(for: languageOrLocale)
    }

    func cachedCloudAudio(for key: String) -> Data? {
        cache.cachedAudio(for: key)
    }

    func storeCachedCloudAudio(_ data: Data, for key: String, maxEntries: Int = 80) {
        cache.store(data, for: key, maxEntries: maxEntries)
    }

    // MARK: - Coordinated TTS & STT Playback/Capture

    func speakEnglish(
        _ text: String,
        accent: EnglishAccentPreference = .us,
        slow: Bool = false,
        cloudTemplate: CloudTTSRequest? = nil
    ) {
        speak(text, localeIdentifier: accent.localeIdentifier, slow: slow, cloudTemplate: cloudTemplate)
    }

    func speakWithPreferences(
        _ text: String,
        localeIdentifier: String = "en-US",
        slow: Bool = false,
        providers: [ProviderConfig],
        gate: AIConsentGate
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let prefs = AppPreferences.shared
        guard prefs.useCloudTTS else {
            speak(cleaned, localeIdentifier: localeIdentifier, slow: slow, cloudTemplate: nil)
            return
        }
        ChatCloudTTSCoordinator.authorizeAndBuildTemplate(
            state: {
                ChatCloudTTSCoordinator.Configuration(
                    useCloudTTS: prefs.useCloudTTS,
                    providers: providers,
                    preferredProviderID: prefs.cloudTTSProviderID,
                    model: prefs.cloudTTSModel,
                    voice: prefs.cloudTTSVoice
                )
            },
            gate: gate
        ) { [weak self] template in
            self?.speak(cleaned, localeIdentifier: localeIdentifier, slow: slow, cloudTemplate: template)
        }
    }

    func speak(
        _ text: String,
        localeIdentifier: String = "en-US",
        slow: Bool = false,
        cloudTemplate: CloudTTSRequest? = nil
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        recognizer.stopRecording()
        SpeechService.shared.stopDictationIfActive()
        SpeechService.shared.stopSpeaking()
        speechError = nil
        player.speak(cleaned, localeIdentifier: localeIdentifier, slow: slow, cloudTemplate: cloudTemplate)
    }

    func stopSpeaking() {
        player.stopSpeaking()
    }

    func startEnglishRecording(
        accent: EnglishAccentPreference = .us,
        onLiveUpdate: @escaping CoachSpeechRecognizer.LiveUpdateHandler
    ) {
        startLanguageRecording(localeIdentifier: accent.localeIdentifier, onLiveUpdate: onLiveUpdate)
    }

    func startLanguageRecording(
        localeIdentifier: String,
        onLiveUpdate: @escaping CoachSpeechRecognizer.LiveUpdateHandler
    ) {
        if recognizer.isCaptureActive {
            recognizer.stopRecording()
            return
        }
        player.stopSpeaking()
        SpeechService.shared.stopDictationIfActive()
        SpeechService.shared.stopSpeaking()
        speechError = nil
        recognizer.startRecording(localeIdentifier: localeIdentifier, onLiveUpdate: onLiveUpdate)
    }

    func stopRecording() {
        recognizer.stopRecording()
    }

    func stopRecordingGracefully(graceMilliseconds: Int = 550) async {
        await recognizer.stopRecordingGracefully(graceMilliseconds: graceMilliseconds)
    }
}
