import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class CoachTTSPlayer: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private(set) var isSpeaking = false
    private(set) var isSynthesizingCloudSpeech = false
    var speechError: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var activeUtteranceID: ObjectIdentifier?
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var activePlayerID: ObjectIdentifier?
    @ObservationIgnored private var cloudTask: Task<Void, Never>?
    @ObservationIgnored private var playbackToken: UUID?

    @ObservationIgnored private let audioSession: VoiceAudioSession
    @ObservationIgnored private let cache: CoachTTSAudioCache
    @ObservationIgnored private let selectVoice: @MainActor (String) -> AVSpeechSynthesisVoice?

    init(
        audioSession: VoiceAudioSession,
        cache: CoachTTSAudioCache = CoachTTSAudioCache(),
        selectVoice: @escaping @MainActor (String) -> AVSpeechSynthesisVoice? = CoachTTSPlayer.bestVoice(forLocaleIdentifier:)
    ) {
        self.audioSession = audioSession
        self.cache = cache
        self.selectVoice = selectVoice
        super.init()
        synthesizer.delegate = self
    }

    func speak(
        _ cleaned: String,
        localeIdentifier: String = "en-US",
        slow: Bool = false,
        cloudTemplate: CloudTTSRequest? = nil
    ) {
        stopSpeaking()
        speechError = nil

        guard let template = cloudTemplate else {
            speakLocally(cleaned, localeIdentifier: localeIdentifier, slow: slow)
            return
        }

        let key = CoachTTSAudioCache.cacheKey(
            baseURL: template.baseURL,
            model: template.model,
            voice: template.voice,
            text: cleaned
        )
        if let cached = cache.cachedAudio(for: key) {
            playMP3Data(cached, slow: slow, fallbackText: cleaned, localeIdentifier: localeIdentifier)
            return
        }

        let token = UUID()
        playbackToken = token
        isSpeaking = true
        isSynthesizingCloudSpeech = true
        cloudTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let req = CloudTTSRequest(
                    providerID: template.providerID,
                    validateBeforeSending: template.validateBeforeSending,
                    baseURL: template.baseURL,
                    apiKey: template.apiKey,
                    apiKeys: template.apiKeys,
                    customHeaders: template.customHeaders,
                    model: template.model,
                    voice: template.voice,
                    input: cleaned
                )
                let mp3 = try await CloudSpeechSynthesizer.synthesize(req)
                guard !Task.isCancelled, self.playbackToken == token else { return }
                self.isSynthesizingCloudSpeech = false
                self.cloudTask = nil
                self.cache.store(mp3, for: key)
                self.playMP3Data(
                    mp3,
                    existingToken: token,
                    slow: slow,
                    fallbackText: cleaned,
                    localeIdentifier: localeIdentifier
                )
            } catch is CancellationError {
                guard self.playbackToken == token else { return }
                self.finishPlayback()
            } catch {
                guard !Task.isCancelled, self.playbackToken == token else { return }
                self.isSynthesizingCloudSpeech = false
                self.cloudTask = nil
                self.playbackToken = nil
                self.speakLocally(cleaned, localeIdentifier: localeIdentifier, slow: slow)
            }
        }
    }

    private func playMP3Data(
        _ data: Data,
        existingToken: UUID? = nil,
        slow: Bool,
        fallbackText: String,
        localeIdentifier: String
    ) {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.enableRate = true
            player.rate = slow ? 0.75 : 1.0
            player.prepareToPlay()
            let pid = ObjectIdentifier(player)
            audioPlayer = player
            activePlayerID = pid
            let token = existingToken ?? UUID()
            playbackToken = token
            isSpeaking = true
            audioSession.activate(owner: token, category: .playback, mode: .spokenAudio, options: [.duckOthers]) { [weak self] error in
                guard let self, self.playbackToken == token, self.activePlayerID == pid else { return }
                if error is CancellationError {
                    self.stopSpeaking()
                } else if error != nil || !player.play() {
                    self.audioPlayer?.stop()
                    self.audioPlayer = nil
                    self.activePlayerID = nil
                    self.playbackToken = nil
                    self.audioSession.release(owner: token)
                    self.speakLocally(fallbackText, localeIdentifier: localeIdentifier, slow: slow)
                }
            }
        } catch {
            if let existingToken {
                playbackToken = nil
                audioSession.release(owner: existingToken)
            }
            speakLocally(fallbackText, localeIdentifier: localeIdentifier, slow: slow)
        }
    }

    private func speakLocally(_ cleaned: String, localeIdentifier: String, slow: Bool) {
        let token = UUID()
        playbackToken = token
        isSpeaking = true
        audioSession.activate(owner: token, category: .playback, mode: .spokenAudio, options: [.duckOthers]) { [weak self] error in
            guard let self, self.playbackToken == token else { return }
            if let error {
                if !(error is CancellationError) { self.speechError = error.localizedDescription }
                self.stopSpeaking()
                return
            }
            let utterance = AVSpeechUtterance(string: cleaned)
            utterance.voice = self.selectVoice(localeIdentifier)
            utterance.rate = slow ? 0.39 : 0.50
            utterance.pitchMultiplier = 1.0
            self.activeUtteranceID = ObjectIdentifier(utterance)
            self.synthesizer.speak(utterance)
        }
    }

    func stopSpeaking() {
        cloudTask?.cancel()
        cloudTask = nil
        isSynthesizingCloudSpeech = false
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        activePlayerID = nil
        if activeUtteranceID != nil {
            synthesizer.stopSpeaking(at: .immediate)
        }
        finishPlayback()
    }

    private func finishPlayback() {
        activeUtteranceID = nil
        activePlayerID = nil
        isSynthesizingCloudSpeech = false
        isSpeaking = false
        if let token = playbackToken {
            playbackToken = nil
            audioSession.release(owner: token)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        handleUtteranceEnd(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        handleUtteranceEnd(ObjectIdentifier(utterance))
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let pid = ObjectIdentifier(player)
        Task { @MainActor in
            guard self.activePlayerID == pid else { return }
            self.audioPlayer = nil
            self.finishPlayback()
        }
    }

    private nonisolated func handleUtteranceEnd(_ id: ObjectIdentifier) {
        Task { @MainActor in
            guard self.activeUtteranceID == id else { return }
            self.finishPlayback()
        }
    }

    static func bestVoice(forLocaleIdentifier rawLocale: String) -> AVSpeechSynthesisVoice? {
        let mappedLocale = Self.speechLocaleIdentifier(for: rawLocale)
        let targetLang = mappedLocale.lowercased()
        let prefix = String(targetLang.prefix(2))
        let allVoices = AVSpeechSynthesisVoice.speechVoices()
        let exact = allVoices.filter { $0.language.lowercased() == targetLang }
        if let premium = exact.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return premium
        }
        let regional = allVoices.filter { $0.language.lowercased().hasPrefix(prefix) }
        if let regionalBest = regional.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return regionalBest
        }
        return AVSpeechSynthesisVoice(language: mappedLocale) ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    nonisolated static func speechLocaleIdentifier(for languageOrLocale: String) -> String {
        switch languageOrLocale {
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "es": return "es-ES"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "ko": return "ko-KR"
        case "it": return "it-IT"
        case "zh-Hans", "zh": return "zh-CN"
        default: return languageOrLocale
        }
    }
}
