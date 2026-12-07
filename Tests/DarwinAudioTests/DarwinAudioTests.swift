import AVFoundation
import DarwinHost
import DynamicAudio
import DynamicFiles
import DynamicRuntime
import Foundation
import Testing
import RuntimeAudio
import RuntimeHost
@testable import DarwinAudio

/// What the host tells the guest, written down.
final class RecordingDelegate: AudioOutputDelegate {
    var states: [Int32] = []
    var finished: [Int32] = []
    func didChangeState(_ state: Int32) { states.append(state) }
    func didFinish(_ voice: Int32) { finished.append(voice) }
}

final class RecordingLoad: SoundLoadCallback {
    var sound: (any Sound)?
    var failure: Int32?
    func didLoad(_ sound: any Sound) { self.sound = sound }
    func didFail(_ code: Int32) { failure = code }
}

final class RecordingStreamDelegate: AudioStreamDelegate {
    var asked: [Int32] = []
    func needsFrames(_ frames: Int32) { asked.append(frames) }
}

/// `AVAudioEngine` rendering offline, with no device: what it mixes is
/// read back and measured. Serialized: `HostAudioOutput` is shared.
@Suite(.serialized) @MainActor final class DarwinAudioTests {

    static let rate = 44100.0

    let directory: URL

    let platform = AVAudioPlatform(sampleRate: DarwinAudioTests.rate, manualRendering: true)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DarwinAudioTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try HostFiles.configure(HostFiles.Configuration(directories: [.caches: directory.path]))
        HostAudioOutput.reset()
        HostAudioOutput.platform = platform
        HostAudioOutput.work = { $0() }
        HostAudioOutput.deliver = { $0() }
        HostAudioSession.reset()
    }

    deinit {
        HostAudioOutput.reset()
        try? FileManager.default.removeItem(at: directory)
    }

    /// A WAV file of 16-bit PCM: a 440 Hz tone at `amplitude`.
    static func wav(seconds: Double, rate: Int = 44100, channels: Int = 1, amplitude: Double = 16000) -> [UInt8] {
        let frames = Int(Double(rate) * seconds)
        var data = [UInt8]()
        func append(_ value: UInt32, _ bytes: Int) {
            for index in 0..<bytes {
                data.append(UInt8((value >> (8 * UInt32(index))) & 0xFF))
            }
        }
        data += Array("RIFF".utf8)
        append(UInt32(36 + frames * 2 * channels), 4)
        data += Array("WAVEfmt ".utf8)
        append(16, 4)
        append(1, 2)
        append(UInt32(channels), 2)
        append(UInt32(rate), 4)
        append(UInt32(rate * 2 * channels), 4)
        append(UInt32(2 * channels), 2)
        append(16, 2)
        data += Array("data".utf8)
        append(UInt32(frames * 2 * channels), 4)
        for index in 0..<frames {
            let sample = Int16(sin(Double(index) * 2 * .pi * 440 / Double(rate)) * amplitude)
            for _ in 0..<channels {
                append(UInt32(UInt16(bitPattern: sample)), 2)
            }
        }
        return data
    }

    /// An output, and its engine.
    func output(_ delegate: RecordingDelegate = RecordingDelegate()) throws -> (HostAudioOutput, AVAudioOutput) {
        let output = HostAudioOutput.make(delegate)
        let engine = try #require(platform.lastOutput)
        return (output, engine)
    }

    /// A sound decoded from bytes.
    func sound(_ output: HostAudioOutput, _ bytes: [UInt8], streaming: Bool = false) throws -> any Sound {
        let load = RecordingLoad()
        output.decode(bytes, streaming: streaming, callback: load)
        return try #require(load.sound, "failed with \(load.failure ?? 0)")
    }

    /// Renders `seconds` of the mix: each channel's loudest sample, and
    /// how many frames had sound.
    func render(_ engine: AVAudioOutput, seconds: Double) throws -> (left: Float, right: Float, sounding: Int) {
        let format = engine.engine.manualRenderingFormat
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        var left: Float = 0, right: Float = 0, sounding = 0
        var remaining = Int(seconds * Self.rate)
        while remaining > 0 {
            let frames = AVAudioFrameCount(min(remaining, 4096))
            let status = try engine.engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            let data = try #require(buffer.floatChannelData)
            for frame in 0..<Int(buffer.frameLength) {
                let l = abs(data[0][frame]), r = abs(data[1][frame])
                left = max(left, l)
                right = max(right, r)
                if l > 0.001 || r > 0.001 {
                    sounding += 1
                }
            }
            remaining -= Int(frames)
        }
        return (left, right, sounding)
    }

    /// Lets the main queue run what the audio thread sent it.
    func settle() async throws {
        for _ in 0..<5 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Decoding

    @Test func soundsAreDecodedToTheDeviceRate() throws {
        let (output, _) = try output()
        let sound = try sound(output, Self.wav(seconds: 0.5, rate: 8000, channels: 2))
        #expect(abs(sound.duration() - 0.5) < 0.01)
        #expect(sound.channels() == 2)
        let decoded = try #require(try AudioDecoding.decode(.data(Self.wav(seconds: 0.5, rate: 8000)), streaming: false, sampleRate: Self.rate).get() as? DecodedSound)
        #expect(decoded.buffer.format.sampleRate == Self.rate)
        #expect(abs(Int(decoded.buffer.frameLength) - 22050) < 100)
    }

    /// The rate the host app starts with, asked of a real engine: a host
    /// with no output device gets 48 kHz.
    @Test func theDeviceRateIsAsked() {
        let rate = AVAudioPlatform.deviceRate()
        #expect(rate >= 8000 && rate <= 384_000)
    }

    @Test func whatIsNotSoundIsRefused() throws {
        let (output, _) = try output()
        let load = RecordingLoad()
        output.decode(Array("not a sound at all".utf8), streaming: false, callback: load)
        #expect(load.failure == AudioError.unsupportedFormat.rawValue)
        let missing = RecordingLoad()
        output.load(FileDirectory.caches.rawValue, path: "missing.wav", streaming: false, callback: missing)
        #expect(missing.failure == AudioError.notFound.rawValue)
    }

    @Test func filesAreFoundAndCanStream() throws {
        try Data(Self.wav(seconds: 1)).write(to: directory.appendingPathComponent("theme.wav"))
        let (output, _) = try output()
        let load = RecordingLoad()
        output.load(FileDirectory.caches.rawValue, path: "theme.wav", streaming: true, callback: load)
        let sound = try #require(load.sound)
        #expect(sound.isStreaming() && abs(sound.duration() - 1) < 0.01)
    }

    @Test func bytesAreNamedByWhatTheyStartWith() {
        #expect(AudioDecoding.fileExtension(of: Array("RIFF....WAVE".utf8)) == "wav")
        #expect(AudioDecoding.fileExtension(of: Array("ID3\u{4}".utf8)) == "mp3")
        #expect(AudioDecoding.fileExtension(of: [0xFF, 0xFB, 0x90]) == "mp3")
        #expect(AudioDecoding.fileExtension(of: Array("....ftypM4A ".utf8)) == "m4a")
        #expect(AudioDecoding.fileExtension(of: Array("fLaC".utf8)) == "flac")
    }

    // MARK: Playing

    @Test func panPlacesASound() throws {
        let (output, engine) = try output()
        let tone = try sound(output, Self.wav(seconds: 1))
        let voice = try #require(output.play(tone, volume: 1, pan: -1, rate: 1, loops: 0))
        let left = try render(engine, seconds: 0.1)
        #expect(left.left > 0.2 && left.right < 0.01, "hard left: \(left)")
        voice.setPan(1)
        // The mixer takes a change in over its next few renders.
        _ = try render(engine, seconds: 0.05)
        let right = try render(engine, seconds: 0.05)
        #expect(right.right > 0.2 && right.left < 0.01, "hard right: \(right)")
    }

    @Test func volumeScalesASound() throws {
        let (output, engine) = try output()
        let tone = try sound(output, Self.wav(seconds: 1))
        let voice = try #require(output.play(tone, volume: 0, pan: 0, rate: 1, loops: 0))
        let quiet = try render(engine, seconds: 0.05)
        #expect(quiet.sounding == 0, "\(quiet)")
        voice.setVolume(1)
        #expect(try render(engine, seconds: 0.05).sounding > 0)
        output.setVolume(0)
        _ = try render(engine, seconds: 0.05)
        let master = try render(engine, seconds: 0.05)
        #expect(master.sounding == 0, "the master volume: \(master)")
    }

    @Test func aVoiceEndsAndIsReported() async throws {
        let delegate = RecordingDelegate()
        let (output, engine) = try output(delegate)
        let tone = try sound(output, Self.wav(seconds: 0.1))
        let voice = try #require(output.play(tone, volume: 1, pan: 0, rate: 1, loops: 0))
        let heard = try render(engine, seconds: 0.3)
        #expect(abs(heard.sounding - 4410) < 200, "a tenth of a second: \(heard.sounding)")
        try await settle()
        #expect(delegate.finished == [voice.identifier()])
        #expect(HostAudioOutput.voiceCount == 0)
    }

    @Test func loopsAndRateChangeHowLongItPlays() async throws {
        let delegate = RecordingDelegate()
        let (output, engine) = try output(delegate)
        let tone = try sound(output, Self.wav(seconds: 0.1))
        _ = output.play(tone, volume: 1, pan: 0, rate: 1, loops: 2)
        var looped = 0
        for _ in 0..<5 {
            looped += try render(engine, seconds: 0.1).sounding
            try await settle()
        }
        #expect(abs(looped - 13230) < 400, "three times: \(looped)")
        _ = output.play(tone, volume: 1, pan: 0, rate: 2, loops: 0)
        let fast = try render(engine, seconds: 0.2)
        #expect(abs(fast.sounding - 2205) < 300, "twice as fast: \(fast.sounding)")
        try await settle()
        #expect(delegate.finished.count == 2)
    }

    @Test func aVoiceStoppedEndsAtOnce() throws {
        let delegate = RecordingDelegate()
        let (output, engine) = try output(delegate)
        let tone = try sound(output, Self.wav(seconds: 0.2))
        let voice = try #require(output.play(tone, volume: 1, pan: 0, rate: 1, loops: -1))
        #expect(try render(engine, seconds: 0.5).sounding > 20000, "it loops")
        voice.stop()
        #expect(delegate.finished == [voice.identifier()])
        #expect(try render(engine, seconds: 0.05).sounding == 0)
    }

    @Test func aStreamingSoundPlaysThroughAndLoops() async throws {
        let delegate = RecordingDelegate()
        let (output, engine) = try output(delegate)
        let music = try sound(output, Self.wav(seconds: 0.6), streaming: true)
        _ = try #require(output.play(music, volume: 1, pan: 0, rate: 1, loops: 1))
        #expect(output.play(music, volume: 1, pan: 0, rate: 1, loops: 0) == nil, "once at a time")
        var sounding = 0
        for _ in 0..<8 {
            sounding += try render(engine, seconds: 0.2).sounding
            try await settle()
        }
        #expect(abs(sounding - 52920) < 2000, "twice through: \(sounding)")
        #expect(delegate.finished.count == 1)
    }

    // MARK: Streams

    @Test func aStreamPlaysWhatIsWrittenAndAsksForMore() async throws {
        let (output, engine) = try output()
        let stream = try #require(output.makeStream(22050, channels: 1))
        let delegate = RecordingStreamDelegate()
        stream.setDelegate(delegate)
        #expect(stream.capacity() == 4410)
        var bytes: [UInt8] = []
        for _ in 0..<4410 {
            bytes += [0x80, 0x3E]          // 16000
        }
        #expect(stream.write(bytes + [1]) == 4410, "whole frames, as many as fit")
        #expect(stream.write([0, 0]) == 0, "it's full")
        let heard = try render(engine, seconds: 0.05)
        #expect(heard.left > 0.3 && abs(heard.left - heard.right) < 0.01)
        #expect(try render(engine, seconds: 0.15).sounding > 0)
        try await settle()
        #expect(delegate.asked.count == 1, "asked once when it fell below half")
        let silent = try render(engine, seconds: 0.1)
        #expect(silent.sounding < 2000, "it ran dry, and plays silence")
    }

    @Test func aPausedStreamKeepsItsPlace() throws {
        let (output, engine) = try output()
        let stream = try #require(output.makeStream(44100, channels: 2))
        _ = stream.write(Array(repeating: 0x40, count: 4 * 2000))
        stream.setPaused(true)
        #expect(try render(engine, seconds: 0.05).sounding == 0)
        #expect(stream.queuedFrames() == 2000)
        stream.setPaused(false)
        _ = try render(engine, seconds: 0.01)
        #expect(stream.queuedFrames() < 2000)
        stream.clear()
        #expect(stream.queuedFrames() == 0)
    }

    // MARK: The session

    @Test func mediaKeepsTheSessionsCategory() {
        HostAudioSession.set(.game(mixes: true), for: "DarwinAudio")
        #expect(HostAudioSession.categoryName == "ambient")
        HostAudioSession.set(.game(mixes: false), for: "DarwinAudio")
        #expect(HostAudioSession.categoryName == "soloAmbient")
        HostAudioSession.set(.media, for: "DarwinMedia")
        #expect(HostAudioSession.categoryName == "playback")
    }

    @Test func theModuleRegistersTheSharedContracts() {
        #expect(DarwinAudio.contracts.map(\.name) == HostAudioModule.contracts.map(\.name))
        #expect(DarwinAudio.permissionProviders()[.audio]?.status() == .granted)
    }
}
