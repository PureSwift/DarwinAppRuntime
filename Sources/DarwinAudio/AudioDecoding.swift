import AVFoundation
import DynamicAudio
import Foundation
import RuntimeAudio

/// A sound decoded whole into memory, at the output's rate: an effect.
final class DecodedSound: PlatformSound {

    let buffer: AVAudioPCMBuffer

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    var duration: Double {
        Double(buffer.frameLength) / buffer.format.sampleRate
    }

    var channels: Int {
        Int(buffer.format.channelCount)
    }
}

/// A sound decoded as it plays: music. It keeps the file, and the bytes it
/// was given in a temporary file until it goes.
final class StreamedSound: PlatformSound {

    let url: URL

    let duration: Double

    let channels: Int

    /// The format its voices are given.
    let format: AVAudioFormat

    private let isTemporary: Bool

    init(url: URL, temporary: Bool, file: AVAudioFile, format: AVAudioFormat) {
        self.url = url
        self.isTemporary = temporary
        self.format = format
        duration = Double(file.length) / file.processingFormat.sampleRate
        channels = Int(format.channelCount)
    }

    deinit {
        if isTemporary {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Reads a file through a converter into the output's format: 32-bit
/// float, deinterleaved, at the output's rate, with one or two channels.
final class FileReader {

    let file: AVAudioFile

    let format: AVAudioFormat

    private let converter: AVAudioConverter

    private var atEnd = false

    init(_ file: AVAudioFile, format: AVAudioFormat) throws(AudioError) {
        guard let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
            throw .unsupportedFormat
        }
        converter.downmix = true
        self.file = file
        self.format = format
        self.converter = converter
    }

    /// The output format a file's sound is decoded to.
    static func format(for file: AVAudioFile, sampleRate: Double) -> AVAudioFormat? {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: min(file.processingFormat.channelCount, 2))
    }

    /// Up to `frames` frames; nil at the end.
    func read(_ frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        let inputFormat = file.processingFormat
        let file = self.file
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [weak self] wanted, outStatus in
            guard let self, !self.atEnd,
                  let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: max(wanted, 1024)) else {
                outStatus.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: input, frameCount: max(wanted, 1024))
            } catch {
                self.atEnd = true
                outStatus.pointee = .endOfStream
                return nil
            }
            if input.frameLength == 0 {
                self.atEnd = true
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    /// Back to the start, for a loop.
    func rewind() {
        file.framePosition = 0
        converter.reset()
        atEnd = false
    }

    /// The whole file, in one buffer.
    func readAll() -> AVAudioPCMBuffer? {
        var chunks: [AVAudioPCMBuffer] = []
        var total: AVAudioFrameCount = 0
        while let chunk = read(32768) {
            chunks.append(chunk)
            total += chunk.frameLength
        }
        guard total > 0, let whole = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total),
              let target = whole.floatChannelData else { return nil }
        var offset = 0
        for chunk in chunks {
            guard let source = chunk.floatChannelData else { continue }
            for channel in 0..<Int(format.channelCount) {
                (target[channel] + offset).update(from: source[channel], count: Int(chunk.frameLength))
            }
            offset += Int(chunk.frameLength)
        }
        whole.frameLength = total
        return whole
    }
}

/// Decodes files and bytes with `AVAudioFile`: WAV, MP3, AAC, ALAC, FLAC
/// and the other formats Core Audio reads.
enum AudioDecoding {

    static func decode(_ source: HostAudioSource, streaming: Bool, sampleRate: Double) -> Result<any PlatformSound, AudioError> {
        let url: URL
        let temporary: Bool
        switch source {
        case .file(let path):
            url = URL(fileURLWithPath: path)
            temporary = false
        case .data(let bytes):
            // `AVAudioFile` reads files, and goes by their extension.
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("sound-\(UUID().uuidString)")
                .appendingPathExtension(fileExtension(of: bytes))
            do {
                try Data(bytes).write(to: url)
            } catch {
                return .failure(.unavailable)
            }
            temporary = true
        }
        let result = open(url, temporary: temporary, streaming: streaming, sampleRate: sampleRate)
        if temporary, !streaming || (try? result.get()) == nil {
            try? FileManager.default.removeItem(at: url)
        }
        return result
    }

    private static func open(_ url: URL, temporary: Bool, streaming: Bool, sampleRate: Double) -> Result<any PlatformSound, AudioError> {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let format = FileReader.format(for: file, sampleRate: sampleRate) else {
            return .failure(.unsupportedFormat)
        }
        if streaming {
            return .success(StreamedSound(url: url, temporary: temporary, file: file, format: format))
        }
        do throws(AudioError) {
            guard let buffer = try FileReader(file, format: format).readAll() else {
                return .failure(.unsupportedFormat)
            }
            return .success(DecodedSound(buffer))
        } catch {
            return .failure(error)
        }
    }

    /// The extension Core Audio expects for a file's first bytes.
    static func fileExtension(of bytes: [UInt8]) -> String {
        func starts(_ text: String, at offset: Int = 0) -> Bool {
            let magic = Array(text.utf8)
            return bytes.count >= offset + magic.count && Array(bytes[offset..<(offset + magic.count)]) == magic
        }
        if starts("RIFF") { return "wav" }
        if starts("FORM") { return "aiff" }
        if starts("caff") { return "caf" }
        if starts("fLaC") { return "flac" }
        if starts("OggS") { return "ogg" }
        if starts("ftyp", at: 4) { return "m4a" }
        if starts("ID3") || (bytes.count > 1 && bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0) { return "mp3" }
        return "wav"
    }
}
