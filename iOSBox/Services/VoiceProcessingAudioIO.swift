import AudioToolbox
import Foundation
import os
import Synchronization

/// Preallocated PCM storage. The owner synchronizes its cursors; copies can cross the end once.
private final class PCMByteBuffer: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutableRawPointer

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(byteCount: capacity, alignment: MemoryLayout<Int16>.alignment)
    }

    deinit { storage.deallocate() }

    func write(_ source: UnsafeRawPointer, at cursor: Int, count: Int, muted: Bool = false) {
        let start = cursor % capacity
        let first = min(count, capacity - start)
        if muted {
            memset(storage + start, 0, first)
            if first < count { memset(storage, 0, count - first) }
        } else {
            memcpy(storage + start, source, first)
            if first < count { memcpy(storage, source + first, count - first) }
        }
    }

    func read(into destination: UnsafeMutableRawPointer, at cursor: Int, count: Int) {
        let start = cursor % capacity
        let first = min(count, capacity - start)
        memcpy(destination, storage + start, first)
        if first < count { memcpy(destination + first, storage, count - first) }
    }
}

final class VoiceCaptureMute: Sendable {
    let muted = Atomic(false)
}

/// A single full-duplex audio unit gives the system echo canceller the exact speaker reference.
final class VoiceProcessingAudioIO: @unchecked Sendable {
    private struct Playback {
        var reserveBytes: Int
        var cleanTurns = 0
        var ducked = false
        var volume = 1.0

        mutating func adjustReserve(minimum: Int) {
            guard hasRendered else { return }
            guard complete, queued == 0, gaps == 0, gapFrames == 0 else {
                cleanTurns = 0
                return
            }
            cleanTurns = min(cleanTurns + 1, 6)
            // Keep the normal reserve for three clean turns after a gap.
            let reduction = cleanTurns >= 5 ? 80 : (cleanTurns >= 4 ? 40 : 0)
            let floor = max(2, minimum - reduction * VoiceProcessingAudioIO.bytesPerMillisecond)
            reserveBytes = max(floor, reserveBytes - 40 * VoiceProcessingAudioIO.bytesPerMillisecond)
        }
        var readOffset = 0
        var writeOffset = 0
        var queued = 0
        var rendered: Int64 = 0
        var playing = false
        var complete = false
        var hasRendered = false
        var gapFrames = 0
        var longestGapFrames = 0
        var gaps = 0
        var firstOutputTime: UInt64?
        var lastOutputTime: UInt64 = 0

    }

    // 24 kHz mono Int16 playback. Grow once per audible underrun, decay after a clean reply.
    private static let bytesPerMillisecond = 48
    private static let maximumReserve = 640 * bytesPerMillisecond
    private let immediatePlayback: Bool
    private let minimumReserve: Int
    private let output: OSAllocatedUnfairLock<Playback>
    private let captured = Atomic(0)
    private let captureRead = Atomic(0)
    private let captureWrite = Atomic(0)
    private let captureBuffer: PCMByteBuffer
    private let playbackBuffer = PCMByteBuffer(capacity: maxQueuedBytes)
    private let lifecycleLock = NSLock()
    private let activeUnit = Atomic<UInt>(0)
    private let running = Atomic<Bool>(false)
    private var captureDrain: DispatchSourceTimer?
    private let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
    private var unit: AudioUnit?
    private let sampleCapacity = 8192
    private static let maxQueuedBytes = 24_000 * 2 * 60
    private let input: UnsafeMutablePointer<Int16>
    var isRunning: Bool { running.load(ordering: .acquiring) }
    var microphone: AsyncStream<Data> { stream.stream }
    var capturedFrames: Int { captured.load(ordering: .relaxed) }
    var renderedFrames: Int64 { output.withLock { $0.rendered } }
    var longestGapFrames: Int { output.withLock { $0.longestGapFrames } }
    var gapCount: Int { output.withLock { $0.gaps } }
    var firstOutputTime: UInt64? { output.withLock { $0.firstOutputTime } }
    var speakerRecentlyRendered: Bool {
        let last = output.withLock { state in
            immediatePlayback && state.queued > 0 ? DispatchTime.now().uptimeNanoseconds : state.lastOutputTime
        }
        return last != 0 && DispatchTime.now().uptimeNanoseconds - last < 280_000_000
    }

    private let captureMuted: VoiceCaptureMute
    init(coaching: Bool = false, captureMuted: VoiceCaptureMute = VoiceCaptureMute(), immediatePlayback: Bool = false) {
        self.captureMuted = captureMuted
        self.immediatePlayback = immediatePlayback
        self.captureBuffer = PCMByteBuffer(capacity: immediatePlayback ? 0 : 96_000)
        minimumReserve = immediatePlayback ? 2 : (coaching ? 160 : 240) * Self.bytesPerMillisecond
        output = OSAllocatedUnfairLock(initialState: Playback(reserveBytes: minimumReserve))
        input = .allocate(capacity: immediatePlayback ? 0 : sampleCapacity)
    }
    deinit { stop(); input.deallocate() }

    func start() throws {
        try lifecycleLock.withLock { try startLocked() }
    }

    private func startLocked() throws {
        guard unit == nil else { return }
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw CocoaError(.featureUnsupported) }
        try check(AudioComponentInstanceNew(component, &unit))
        guard let unit else { throw CocoaError(.featureUnsupported) }
        do {
            var enabled: UInt32 = 1
            try set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled)
            try set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enabled)
            var format = AudioStreamBasicDescription(mSampleRate: 24_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                mBitsPerChannel: 16, mReserved: 0)
            try set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format)
            try set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format)
            let ref = Unmanaged.passUnretained(self).toOpaque()
            var record = AURenderCallbackStruct(inputProc: { ref, flags, time, bus, frames, _ in
                Unmanaged<VoiceProcessingAudioIO>.fromOpaque(ref).takeUnretainedValue()
                    .capture(flags, time: time, bus: bus, frames: frames)
            }, inputProcRefCon: ref)
            var play = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, buffers in
                guard let buffers, buffers.pointee.mNumberBuffers > 0,
                      let destination = buffers.pointee.mBuffers.mData else { return noErr }
                let requestedBytes = max(0, Int(frames) * 2)
                let availableBytes = Int(buffers.pointee.mBuffers.mDataByteSize)
                let bytes = availableBytes > 0 ? min(requestedBytes, availableBytes) : requestedBytes
                guard bytes > 0 else { return noErr }
                Unmanaged<VoiceProcessingAudioIO>.fromOpaque(ref).takeUnretainedValue().render(into: destination, count: bytes)
                buffers.pointee.mBuffers.mDataByteSize = UInt32(bytes)
                return noErr
            }, inputProcRefCon: ref)
            try set(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &record)
            try set(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &play)
            try check(AudioUnitInitialize(unit))
            let drain = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.iosbox.voice.capture", qos: .userInitiated))
            drain.schedule(deadline: .now(), repeating: .milliseconds(10))
            drain.setEventHandler { [weak self] in self?.drainCapture() }
            captureDrain = drain
            drain.resume()
            activeUnit.store(UInt(bitPattern: unit), ordering: .releasing)
            try check(AudioOutputUnitStart(unit))
            running.store(true, ordering: .releasing)
        } catch { stopLocked(); throw error }
    }

    private func set<T>(_ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
                        _ bus: AudioUnitElement, _ value: inout T) throws {
        try withUnsafePointer(to: &value) { pointer in
            try check(AudioUnitSetProperty(unit, property, scope, bus, pointer, UInt32(MemoryLayout<T>.size)))
        }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func capture(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, time: UnsafePointer<AudioTimeStamp>,
                         bus: UInt32, frames: UInt32) -> OSStatus {
        let bits = activeUnit.load(ordering: .acquiring)
        guard bits != 0, let unit = AudioUnit(bitPattern: bits) else { return noErr }
        guard frames > 0, frames <= sampleCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
            mDataByteSize: frames * 2, mData: UnsafeMutableRawPointer(input)))
        let status = AudioUnitRender(unit, flags, time, bus, frames, &list)
        if status == noErr, list.mBuffers.mDataByteSize > 0, let bytes = list.mBuffers.mData {
            let count = Int(list.mBuffers.mDataByteSize)
            captured.wrappingAdd(count / 2, ordering: .relaxed)
            let write = captureWrite.load(ordering: .relaxed)
            let read = captureRead.load(ordering: .acquiring)
            if count <= captureBuffer.capacity - (write - read) {
                captureBuffer.write(bytes, at: write, count: count, muted: captureMuted.muted.load(ordering: .relaxed))
                captureWrite.store(write + count, ordering: .releasing)
            }
        }
        return status
    }

    private func drainCapture() {
        let read = captureRead.load(ordering: .relaxed)
        let write = captureWrite.load(ordering: .acquiring)
        let count = min(write - read, sampleCapacity * 2)
        guard count > 0 else { return }
        var chunk = Data(count: count)
        chunk.withUnsafeMutableBytes { destination in
            captureBuffer.read(into: destination.baseAddress!, at: read, count: count)
        }
        captureRead.store(read + count, ordering: .releasing)
        stream.continuation.yield(chunk)
    }

    @discardableResult
    func enqueue(_ data: Data) -> Int {
        guard !data.isEmpty, data.count.isMultiple(of: 2) else { return 0 }
        return output.withLock { state in
            guard data.count <= playbackBuffer.capacity - state.queued else { return 0 }
            data.withUnsafeBytes {
                playbackBuffer.write($0.baseAddress!, at: state.writeOffset, count: data.count)
            }
            state.writeOffset = (state.writeOffset + data.count) % playbackBuffer.capacity
            state.queued += data.count
            state.complete = false
            return data.count / 2
        }
    }

    func setDucked(_ ducked: Bool) { output.withLock { $0.ducked = ducked } }
    var reserveMilliseconds: Int { output.withLock { $0.reserveBytes / Self.bytesPerMillisecond } }

    func finishEnqueuing() { output.withLock { $0.complete = true } }

    /// A completed short reply plays immediately. Longer streams first build a reserve against network stalls.
    func render(into destination: UnsafeMutableRawPointer, count: Int) {
        destination.initializeMemory(as: UInt8.self, repeating: 0, count: count)
        // A producer copying a packet cannot block CoreAudio. Preserve queued samples for the next callback.
        _ = output.withLockIfAvailableUnchecked { state in
            if !state.playing { state.playing = state.queued >= state.reserveBytes || (state.complete && state.queued > 0) }
            guard state.playing else {
                if state.hasRendered && !state.complete { state.gapFrames += count / 2 }
                return
            }
            if state.gapFrames > 0 { state.gaps += 1 }
            state.longestGapFrames = max(state.longestGapFrames, state.gapFrames)
            state.gapFrames = 0
            let written = min(count, state.queued)
            playbackBuffer.read(into: destination, at: state.readOffset, count: written)
            if state.ducked || state.volume < 1 {
                let samples = destination.assumingMemoryBound(to: Int16.self)
                let target = state.ducked ? 0.25 : 1.0
                for index in 0..<(written / 2) {
                    state.volume += min(0.004, max(-0.004, target - state.volume))
                    samples[index] = Int16(Double(samples[index]) * state.volume)
                }
            }
            state.readOffset = (state.readOffset + written) % playbackBuffer.capacity
            state.queued -= written
            state.rendered += Int64(written / 2)
            if written > 0 {
                state.hasRendered = true
                state.lastOutputTime = DispatchTime.now().uptimeNanoseconds
                if state.firstOutputTime == nil { state.firstOutputTime = state.lastOutputTime }
            }
            if written < count || (state.complete && state.queued == 0) {
                state.playing = false
                if !immediatePlayback && !state.complete && state.hasRendered {
                    state.gapFrames = (count - written) / 2
                    state.reserveBytes = min(Self.maximumReserve, state.reserveBytes + 80 * Self.bytesPerMillisecond)
                }
            }
        }
    }

    func beginItem() {
        output.withLock { state in
            state.adjustReserve(minimum: minimumReserve)
            state.hasRendered = false
            state.gapFrames = 0
            state.longestGapFrames = 0
            state.gaps = 0
            state.firstOutputTime = nil
            if state.queued == 0 { state.playing = false }
        }
    }
    func discardPlayback() {
        output.withLock { state in
            // Discarding queued audio does not remove the echo of the last rendered samples.
            state.adjustReserve(minimum: minimumReserve)
            state = Playback(reserveBytes: state.reserveBytes, cleanTurns: state.cleanTurns, lastOutputTime: state.lastOutputTime)
        }
    }

    func stop() {
        lifecycleLock.withLock { stopLocked() }
    }

    private func stopLocked() {
        if let unit {
            AudioOutputUnitStop(unit)
            activeUnit.store(0, ordering: .releasing)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            self.unit = nil
        } else {
            activeUnit.store(0, ordering: .releasing)
        }
        running.store(false, ordering: .releasing)
        captureDrain?.cancel()
        captureDrain = nil
        stream.continuation.finish()
    }
}
