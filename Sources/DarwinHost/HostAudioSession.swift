#if os(iOS)
import AVFoundation
#endif

/// The app's one `AVAudioSession`, shared by the modules that make sound:
/// `DarwinMedia`'s players and `DarwinAudio`'s mixer. Each says what it
/// needs, and the session takes the category that serves them all, so
/// neither undoes the other's.
///
/// | Needs | Category |
/// |---|---|
/// | media | `.playback`: plays with the silent switch on, and silences other apps |
/// | game sound that mixes with others | `.ambient`: follows the silent switch, under the user's music |
/// | game sound alone | `.soloAmbient`: follows the silent switch, silences other apps |
///
/// Media wins: a music app that also plays effects keeps playing on
/// silent. A Mac has no session, and does nothing. Main thread only.
public enum HostAudioSession {

    /// What a module needs from the session.
    public enum Need: Equatable {
        /// Songs, podcasts and video.
        case media
        /// A game's effects and music: `mixes` lets other apps' sound go on.
        case game(mixes: Bool)
    }

    nonisolated(unsafe) private static var needs: [String: Need] = [:]

    /// The category the needs so far call for, as a name, for tests and
    /// logs: `playback`, `ambient`, `soloAmbient` or `none`.
    public static var categoryName: String {
        switch chosen {
        case .media: "playback"
        case .game(mixes: true): "ambient"
        case .game(mixes: false): "soloAmbient"
        case nil: "none"
        }
    }

    /// Says what `module` needs, and sets the category to serve every
    /// module that has said so.
    public static func set(_ need: Need, for module: String) {
        needs[module] = need
        apply()
    }

    /// Forgets every module's need, for tests.
    public static func reset() {
        needs = [:]
    }

    private static var chosen: Need? {
        if needs.values.contains(.media) {
            return .media
        }
        if needs.values.contains(.game(mixes: false)) {
            return .game(mixes: false)
        }
        return needs.isEmpty ? nil : .game(mixes: true)
    }

    private static func apply() {
        #if os(iOS)
        let category: AVAudioSession.Category
        switch chosen {
        case .media: category = .playback
        case .game(mixes: true): category = .ambient
        case .game(mixes: false): category = .soloAmbient
        case nil: return
        }
        let session = AVAudioSession.sharedInstance()
        guard session.category != category else { return }
        do {
            try session.setCategory(category, mode: .default)
        } catch {
            AppHost.logger.error("Couldn't set the audio session's category: \(error.localizedDescription, privacy: .public)")
        }
        #endif
    }
}
