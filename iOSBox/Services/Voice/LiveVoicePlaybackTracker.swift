@preconcurrency import AVFAudio
import Foundation
import FugueLLM

@MainActor
protocol LiveVoicePlaybackOutput: AnyObject {
    func beginPlaybackItem()
    func finishEnqueuingPlayback()
    func enqueuePCM24kMonoInt16(_ data: Data) -> Int
    func playedFrames() -> AVAudioFramePosition
    func stopAndDiscardPlayback(resumePlayer: Bool)
}

extension VoiceAudioPipeline: LiveVoicePlaybackOutput {}

/// Tracks rendered vs queued PCM24k playback frames and handles barge-in truncation without
/// triggering SwiftUI `@Observable` invalidations on every audio packet.
@MainActor
final class LiveVoicePlaybackTracker {
    private(set) var outputAudioFrames = 0

    private var playbackItem: String?
    private var discardedItems: Set<String> = []
    private var discardedOrder: [String] = []
    private static let maxDiscardedItems = 32
    private var playbackStart: AVAudioFramePosition = 0
    private var playbackFrames: AVAudioFramePosition = 0
    private var receivedPlaybackEnd = false
    private var playbackContentIndex = 0

    func isDiscarded(_ itemID: String) -> Bool {
        discardedItems.contains(itemID)
    }

    private func recordDiscarded(_ itemID: String) {
        guard discardedItems.insert(itemID).inserted else { return }
        discardedOrder.append(itemID)
        if discardedOrder.count > Self.maxDiscardedItems {
            let evicted = discardedOrder.removeFirst()
            discardedItems.remove(evicted)
        }
    }

    func reset() {
        outputAudioFrames = 0
        playbackItem = nil
        discardedItems.removeAll()
        discardedOrder.removeAll()
        playbackStart = 0
        playbackFrames = 0
        receivedPlaybackEnd = false
        playbackContentIndex = 0
    }

    func enqueueAudio(
        itemID: String,
        contentIndex: Int,
        pcmData: Data,
        pipeline: (any LiveVoicePlaybackOutput)?,
        meters: LiveVoiceAudioMeters
    ) {
        guard !discardedItems.contains(itemID) else { return }
        if playbackItem != itemID {
            pipeline?.beginPlaybackItem()
            receivedPlaybackEnd = false
            let played = pipeline?.playedFrames() ?? 0
            playbackStart = max(played, playbackStart + playbackFrames)
            playbackFrames = 0
            playbackItem = itemID
            playbackContentIndex = contentIndex
        }
        meters.outputAudioLevel = PCM16Resampler.normalizedAudioLevel(pcmData)
        let frames = pipeline?.enqueuePCM24kMonoInt16(pcmData) ?? 0
        playbackFrames += AVAudioFramePosition(frames)
        outputAudioFrames += frames
    }

    func enqueueDirectPCM(
        _ pcmData: Data,
        pipeline: (any LiveVoicePlaybackOutput)?
    ) {
        outputAudioFrames += pipeline?.enqueuePCM24kMonoInt16(pcmData) ?? 0
    }

    func finishItem(
        _ itemID: String,
        pipeline: (any LiveVoicePlaybackOutput)?,
        meters: LiveVoiceAudioMeters
    ) {
        guard itemID == playbackItem else { return }
        receivedPlaybackEnd = true
        meters.outputAudioLevel = 0
        pipeline?.finishEnqueuingPlayback()
    }

    func renderedItemFrames(pipeline: (any LiveVoicePlaybackOutput)?) -> AVAudioFramePosition {
        let played = pipeline?.playedFrames() ?? 0
        return max(0, min(playbackFrames, played - playbackStart))
    }

    func finishedPlayingItem(pipeline: (any LiveVoicePlaybackOutput)?) -> Bool {
        receivedPlaybackEnd && playbackFrames > 0 && renderedItemFrames(pipeline: pipeline) == playbackFrames
    }

    func remainingItemFrames(pipeline: (any LiveVoicePlaybackOutput)?) -> AVAudioFramePosition {
        playbackFrames - renderedItemFrames(pipeline: pipeline)
    }

    func interrupt(
        pipeline: (any LiveVoicePlaybackOutput)?,
        adapter: (any RealtimeVoiceProtocolAdapter)?,
        transcript: LiveVoiceTranscriptStore,
        meters: LiveVoiceAudioMeters,
        state: LiveVoiceCallState,
        markTranscriptInterrupted: Bool,
        resumePlayer: Bool = true
    ) -> [String: Any]? {
        guard let item = playbackItem else {
            pipeline?.stopAndDiscardPlayback(resumePlayer: resumePlayer)
            return nil
        }
        let heard = renderedItemFrames(pipeline: pipeline)
        let pending = playbackFrames - heard
        let cutShort = pending > 0 || !receivedPlaybackEnd
        if markTranscriptInterrupted && cutShort {
            transcript.markInterrupted(item: item)
        }
        if cutShort {
            recordDiscarded(item)
        }
        pipeline?.stopAndDiscardPlayback(resumePlayer: resumePlayer)
        playbackItem = nil
        playbackFrames = 0
        receivedPlaybackEnd = false
        playbackStart = 0
        meters.outputAudioLevel = 0
        guard cutShort else { return nil }
        state.interruptedPlaybackCount += 1
        return adapter?.truncateItemFrame(
            itemID: item,
            contentIndex: playbackContentIndex,
            playedMilliseconds: Int(heard * 1000 / 24_000)
        )
    }
}
