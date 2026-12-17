import Foundation

/// Confirm sustained microphone activity during speaker playback. Keep a short lookback so that
/// confirmation delays transmission without clipping the start of a real interruption.
struct PracticeMicrophoneGate {
    private var backgroundRMS = 0.0015
    private var evidenceFrames = 0
    private var holdFrames = 0
    private var lookback: [Data] = []
    private var lookbackFrames = 0

    // Suppress playback first, without committing a cancellation on a short noise.
    private(set) var shouldDuck = false

    mutating func reset() {
        evidenceFrames = 0
        shouldDuck = false
        holdFrames = 0
        lookback.removeAll(keepingCapacity: true)
        lookbackFrames = 0
    }

    mutating func process(_ packet: Data, speakerAudible: Bool, sampleRate: Int = 24_000) -> Data? {
        guard packet.count >= 2, packet.count.isMultiple(of: 2), sampleRate > 0 else { return nil }
        if !speakerAudible {
            let rms = Self.rms(packet)
            if rms < max(0.008, backgroundRMS * 2) { backgroundRMS += (rms - backgroundRMS) * 0.04 }
            let delayedFrames = lookbackFrames
            reset()
            guard delayedFrames > 0 else { return packet }
            var audio = Data(repeating: 0, count: delayedFrames * 2)
            audio.append(packet)
            return audio
        }

        // Capture callbacks vary in size. A single click in a batched callback must not
        // count as speech for the duration of the whole callback.
        let windowBytes = max(1, sampleRate / 50) * 2
        let confirmationFrames = sampleRate * 160 / 1_000
        let threshold = max(0.008, min(0.025, backgroundRMS * 4))
        var output = Data()
        for start in stride(from: packet.startIndex, to: packet.endIndex, by: windowBytes) {
            let window = packet[start..<min(start + windowBytes, packet.endIndex)]
            let frames = window.count / 2
            if Self.rms(window) >= threshold {
                evidenceFrames = min(confirmationFrames, evidenceFrames + frames)
                if holdFrames > 0 || evidenceFrames == confirmationFrames { holdFrames = sampleRate / 4 }
            } else {
                evidenceFrames = 0
            }

            if holdFrames > 0 {
                holdFrames = max(0, holdFrames - frames)
                for previous in lookback { output.append(previous) }
                lookback.removeAll(keepingCapacity: true)
                lookbackFrames = 0
                output.append(window)
            } else {
                lookback.append(window)
                lookbackFrames += frames
                while lookbackFrames > sampleRate / 4 {
                    let oldest = lookback.removeFirst()
                    lookbackFrames -= oldest.count / 2
                    output.append(Data(repeating: 0, count: oldest.count))
                }
            }
        }
        shouldDuck = holdFrames > 0 || evidenceFrames >= sampleRate * 80 / 1_000
        return output.isEmpty ? nil : output
    }

    private static func rms(_ pcm: Data) -> Double {
        let frames = pcm.count / 2
        return pcm.withUnsafeBytes { raw in
            var power = 0.0
            for i in stride(from: 0, to: frames, by: 4) {
                let sample = Double(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
                power += sample * sample
            }
            return sqrt(power / Double((frames + 3) / 4))
        }
    }
}
