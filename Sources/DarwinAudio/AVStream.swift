import AVFoundation
import Foundation
import RuntimeAudio
import os

/// The queue between the main thread, which writes 16-bit samples, and the
/// audio thread, which reads them as floats. The audio thread only tries
/// the lock: when the main thread holds it, that render is silence, and
/// nothing waits.
final class SampleQueue: @unchecked Sendable {

    let channels: Int

    /// Frames.
    let capacity: Int

    private var lock = os_unfair_lock()

    private var samples: [Int16]

    /// Where the next frame is read, in frames.
    private var head = 0

    private var count = 0

    private var paused = false

    /// Whether the main thread has been told the queue is low and hasn't
    /// written since.
    private var lowSent = false

    init(channels: Int, capacity: Int) {
        self.channels = channels
        self.capacity = capacity
        samples = Array(repeating: 0, count: capacity * channels)
    }

    private func locked<Value>(_ body: () -> Value) -> Value {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    /// Queues whole frames of little-endian bytes, as many as fit.
    func write(_ bytes: [UInt8]) -> Int {
        locked {
            let frameSize = channels * 2
            let frames = min(bytes.count / frameSize, capacity - count)
            var tail = (head + count) % capacity
            var index = 0
            for _ in 0..<frames {
                for channel in 0..<channels {
                    samples[tail * channels + channel] = Int16(bitPattern: UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
                    index += 2
                }
                tail = (tail + 1) % capacity
            }
            count += frames
            lowSent = false
            return frames
        }
    }

    var queued: Int {
        locked { count }
    }

    func setPaused(_ paused: Bool) {
        locked { self.paused = paused }
    }

    func clear() {
        locked {
            head = 0
            count = 0
        }
    }

    /// Fills `frames` frames of each channel's floats from the queue, and
    /// silence past it. Returns whether the queue just fell below half,
    /// for the first time since a write. The audio thread calls it.
    /// Nothing is allocated here.
    func render(into buffers: UnsafeMutableAudioBufferListPointer, frames: Int) -> Bool {
        guard os_unfair_lock_trylock(&lock) else {
            for buffer in buffers {
                buffer.mData?.assumingMemoryBound(to: Float.self).update(repeating: 0, count: frames)
            }
            return false
        }
        defer { os_unfair_lock_unlock(&lock) }
        let available = paused ? 0 : min(frames, count)
        for (channel, buffer) in buffers.enumerated() {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let source = min(channel, channels - 1)
            for frame in 0..<available {
                let position = (head + frame) % capacity
                data[frame] = Float(samples[position * channels + source]) / 32768
            }
            if available < frames {
                (data + available).update(repeating: 0, count: frames - available)
            }
        }
        head = (head + available) % capacity
        count -= available
        guard !paused, count < capacity / 2, !lowSent else { return false }
        lowSent = true
        return true
    }
}

/// A stream: an `AVAudioSourceNode` reading a `SampleQueue` into the main
/// mixer, which resamples it. The queue holds a fifth of a second. Main
/// thread only, but for the node's render block.
final class AVStream: PlatformStream {

    let queue: SampleQueue

    let node: AVAudioSourceNode

    private unowned let output: AVAudioOutput

    var closed: (() -> Void)?

    private var isClosed = false

    init?(output: AVAudioOutput, sampleRate: Double, channels: Int, low: @escaping () -> Void) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)) else {
            return nil
        }
        let queue = SampleQueue(channels: channels, capacity: max(Int(sampleRate / 5), 256))
        let lowOnMain = { @Sendable in
            DispatchQueue.main.async { low() }
        }
        node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            if queue.render(into: UnsafeMutableAudioBufferListPointer(audioBufferList), frames: Int(frameCount)) {
                lowOnMain()
            }
            return noErr
        }
        self.queue = queue
        self.output = output
        let engine = output.engine
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func write(_ samples: [UInt8]) -> Int {
        queue.write(samples)
    }

    var queuedFrames: Int {
        queue.queued
    }

    var capacity: Int {
        queue.capacity
    }

    func setPaused(_ paused: Bool) {
        queue.setPaused(paused)
    }

    func setVolume(_ volume: Float) {
        node.volume = volume
    }

    func clear() {
        queue.clear()
    }

    func close() {
        guard !isClosed else { return }
        discard()
        let closed = self.closed
        self.closed = nil
        closed?()
    }

    /// Takes the node out of the engine.
    func discard() {
        guard !isClosed else { return }
        isClosed = true
        output.engine.detach(node)
    }
}
