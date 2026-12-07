import AVFoundation
import DarwinFiles
import DarwinHost
import DynamicAudio
import DynamicRuntime
import Foundation
import RuntimeAudio

/// The audio contracts (`HostRuntime.md` §5.10): `AudioOutput`, its sounds,
/// voices and streams.
///
/// The contract is AppRuntime's `HostAudioOutput`, which finds each file,
/// decodes off the main thread, holds voices until they end and keeps to
/// the voice limit. This module gives it `AVAudioEngine`s
/// (`AVAudioOutput`), `AVAudioFile` to decode, and the audio session, which
/// it shares with `DarwinMedia` (`HostAudioSession`).
public enum DarwinAudio: DarwinHost.HostModule {

    public static var contracts: [ContractDescriptor] {
        HostAudioModule.contracts
    }

    public static func register(in registrar: some ContractRegistrar) {
        // A sound in the bundle or the app's files is found through
        // `HostFiles`, whether or not the app uses `Files` itself.
        DarwinFiles.configureIfNeeded()
        HostAudioOutput.platform = AVAudioPlatform()
        HostAudioModule.register(in: registrar)
    }

    /// No platform asks the user before an app plays sound.
    public static func permissionProviders() -> [Capability: any DarwinHost.PermissionProvider] {
        [.audio: GrantedPermission()]
    }
}

/// `HostAudioOutput`'s platform: an `AVAudioEngine` per output, and
/// `AVAudioFile` to decode, to the device's rate.
public final class AVAudioPlatform: AudioPlatform {

    /// The rate sounds are decoded to: the device's.
    public let sampleRate: Double

    /// Whether outputs render only when asked, with no device: for tests.
    let manualRendering: Bool

    /// The output made last, for tests.
    weak var lastOutput: AVAudioOutput?

    public convenience init() {
        self.init(sampleRate: Self.deviceRate(), manualRendering: false)
    }

    init(sampleRate: Double, manualRendering: Bool) {
        self.sampleRate = sampleRate
        self.manualRendering = manualRendering
    }

    /// The output device's rate, or 48 kHz without one.
    static func deviceRate() -> Double {
        #if os(iOS)
        let rate = AVAudioSession.sharedInstance().sampleRate
        #else
        // The node points back into its engine, which must outlive the
        // question: a temporary engine is released before it's answered.
        let engine = AVAudioEngine()
        let rate = withExtendedLifetime(engine) { engine.outputNode.outputFormat(forBus: 0).sampleRate }
        #endif
        return rate > 0 ? rate : 48000
    }

    public func makeOutput(for output: HostAudioOutput) -> (any PlatformAudioOutput)? {
        // A game's sound, which silences other apps until it says it mixes.
        HostAudioSession.set(.game(mixes: false), for: "DarwinAudio")
        let made = AVAudioOutput(owner: output, sampleRate: sampleRate, manualRendering: manualRendering)
        lastOutput = made
        return made.state == .unavailable ? nil : made
    }

    public func decode(_ source: HostAudioSource, streaming: Bool,
                       completion: @escaping (Result<any PlatformSound, AudioError>) -> Void) {
        completion(AudioDecoding.decode(source, streaming: streaming, sampleRate: sampleRate))
    }
}
