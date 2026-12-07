import AVFoundation
import DarwinHost
import DynamicAudio
import Foundation
import RuntimeAudio
#if canImport(UIKit)
import UIKit
#endif

/// One guest output: an `AVAudioEngine`, whose main mixer mixes a player
/// node and a varispeed per voice and a source node per stream. Main
/// thread only.
final class AVAudioOutput: PlatformAudioOutput {

    weak var owner: HostAudioOutput?

    let engine = AVAudioEngine()

    let sampleRate: Double

    private(set) var state: AudioOutputState = .unavailable

    private var voices: [ObjectIdentifier: AVVoice] = [:]

    private var streams: [ObjectIdentifier: AVStream] = [:]

    private var observers: [NSObjectProtocol] = []

    /// Whether the engine was stopped for the background.
    private var suspended = false

    /// `manualRendering`: the engine renders only when asked, with no
    /// device, as the tests drive it.
    init(owner: HostAudioOutput, sampleRate: Double, manualRendering: Bool) {
        self.owner = owner
        self.sampleRate = sampleRate
        if manualRendering, let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) {
            do {
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            } catch {
                AppHost.logger.error("Couldn't render audio offline: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        _ = engine.mainMixerNode
        state = start() ? .running : .unavailable
        observe()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func start() -> Bool {
        guard !engine.isRunning else { return true }
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            AppHost.logger.error("Couldn't activate the audio session: \(error.localizedDescription, privacy: .public)")
        }
        #endif
        do {
            engine.prepare()
            try engine.start()
            return true
        } catch {
            AppHost.logger.error("Couldn't start the audio engine: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// What stops the engine: a new device, and on iOS an interruption and
    /// the background.
    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // The device changed (headphones, a new default output): the
            // engine stopped, and its players with it.
            self?.restart()
        })
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] notification in
            guard let self, let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.change(to: .interrupted)
            case .ended:
                self.restart()
            @unknown default:
                break
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.engine.isRunning else { return }
            self.suspended = true
            self.engine.pause()
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.suspended else { return }
            self.suspended = false
            self.restart()
        })
        #endif
    }

    /// Starts the engine again, and the voices that were playing.
    func restart() {
        guard start() else {
            change(to: .unavailable)
            return
        }
        voices.values.forEach { $0.resumeAfterRestart() }
        change(to: .running)
    }

    private func change(to state: AudioOutputState) {
        guard state != self.state else { return }
        self.state = state
        owner?.stateChanged(state)
    }

    // MARK: PlatformAudioOutput

    func resume() {
        // Only a browser waits for a user action.
    }

    func setVolume(_ volume: Float) {
        engine.mainMixerNode.outputVolume = volume
    }

    func setMixesWithOthers(_ mixes: Bool) {
        HostAudioSession.set(.game(mixes: mixes), for: "DarwinAudio")
    }

    func play(_ sound: any PlatformSound, volume: Float, pan: Float, rate: Float, loops: Int32,
              finished: @escaping () -> Void) -> (any PlatformVoice)? {
        let source: AVVoice.Source
        switch sound {
        case let decoded as DecodedSound:
            source = .buffer(decoded.buffer)
        case let streamed as StreamedSound:
            guard let file = try? AVAudioFile(forReading: streamed.url),
                  let reader = try? FileReader(file, format: streamed.format) else { return nil }
            source = .file(reader, streamed)
        default:
            return nil
        }
        let voice = AVVoice(output: self, source: source, loops: loops)
        let key = ObjectIdentifier(voice)
        voice.finished = { [weak self] in
            self?.voices[key] = nil
            finished()
        }
        voices[key] = voice
        voice.start(volume: volume, pan: pan, rate: rate, playing: state == .running)
        return voice
    }

    func makeStream(sampleRate: Int, channels: Int, low: @escaping () -> Void) -> (any PlatformStream)? {
        guard let stream = AVStream(output: self, sampleRate: Double(sampleRate), channels: channels, low: low) else {
            return nil
        }
        let key = ObjectIdentifier(stream)
        stream.closed = { [weak self] in
            self?.streams[key] = nil
        }
        streams[key] = stream
        return stream
    }

    func close() {
        voices.values.forEach { $0.discard() }
        voices = [:]
        streams.values.forEach { $0.discard() }
        streams = [:]
        engine.stop()
    }
}

/// A sound playing: a player node through a varispeed into the main
/// mixer. A decoded sound is scheduled whole, a streamed one a quarter of a
/// second at a time; either is kept two items ahead, and loops by
/// scheduling again. Main thread only.
final class AVVoice: PlatformVoice {

    enum Source {
        case buffer(AVAudioPCMBuffer)
        case file(FileReader, StreamedSound)
    }

    let player = AVAudioPlayerNode()

    let varispeed = AVAudioUnitVarispeed()

    private unowned let output: AVAudioOutput

    private let source: Source

    /// Times it starts again after this one; −1 for ever.
    private var loops: Int32

    /// Items scheduled and not yet played.
    private var scheduled = 0

    /// Whether the source has nothing more to schedule.
    private var exhausted = false

    private var paused = false

    private(set) var isDone = false

    var finished: (() -> Void)?

    init(output: AVAudioOutput, source: Source, loops: Int32) {
        self.output = output
        self.source = source
        self.loops = loops
    }

    private var format: AVAudioFormat {
        switch source {
        case .buffer(let buffer): buffer.format
        case .file(let reader, _): reader.format
        }
    }

    func start(volume: Float, pan: Float, rate: Float, playing: Bool) {
        let engine = output.engine
        engine.attach(player)
        engine.attach(varispeed)
        engine.connect(player, to: varispeed, format: format)
        engine.connect(varispeed, to: engine.mainMixerNode, format: format)
        player.volume = volume
        player.pan = pan
        varispeed.rate = rate
        if case .buffer(let buffer) = source, loops < 0 {
            // Until it's stopped: the player repeats it itself.
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            exhausted = true
        } else {
            scheduleAhead()
        }
        if playing {
            player.play()
        }
    }

    /// Keeps two items scheduled.
    private func scheduleAhead() {
        while scheduled < 2, !exhausted, let item = next() {
            scheduled += 1
            player.scheduleBuffer(item, completionCallbackType: .dataRendered) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.played()
                }
            }
        }
        if scheduled == 0 {
            finish()
        }
    }

    /// The next buffer to schedule, looping as asked.
    private func next() -> AVAudioPCMBuffer? {
        switch source {
        case .buffer(let buffer):
            if loops == 0 {
                exhausted = true
            } else {
                loops -= 1
            }
            return buffer
        case .file(let reader, _):
            if let chunk = reader.read(AVAudioFrameCount(reader.format.sampleRate / 4)) {
                return chunk
            }
            guard loops != 0 else {
                exhausted = true
                return nil
            }
            if loops > 0 {
                loops -= 1
            }
            reader.rewind()
            guard let chunk = reader.read(AVAudioFrameCount(reader.format.sampleRate / 4)) else {
                exhausted = true
                return nil
            }
            return chunk
        }
    }

    private func played() {
        guard !isDone else { return }
        scheduled -= 1
        scheduleAhead()
    }

    private func finish() {
        guard !isDone else { return }
        isDone = true
        tearDown()
        let finished = self.finished
        self.finished = nil
        finished?()
    }

    private func tearDown() {
        player.stop()
        let engine = output.engine
        engine.detach(player)
        engine.detach(varispeed)
    }

    /// The output went: no word to anyone.
    func discard() {
        guard !isDone else { return }
        isDone = true
        finished = nil
        tearDown()
    }

    /// The engine started again after stopping, which stopped the player.
    func resumeAfterRestart() {
        guard !isDone, !paused else { return }
        player.play()
    }

    // MARK: PlatformVoice

    var isPlaying: Bool {
        !isDone && !paused && player.isPlaying
    }

    func setPaused(_ paused: Bool) {
        guard !isDone, paused != self.paused else { return }
        self.paused = paused
        if paused {
            player.pause()
        } else if output.state == .running {
            player.play()
        }
    }

    func setVolume(_ volume: Float) {
        player.volume = volume
    }

    func setPan(_ pan: Float) {
        player.pan = pan
    }

    func setRate(_ rate: Float) {
        varispeed.rate = rate
    }

    func stop() {
        finish()
    }
}
