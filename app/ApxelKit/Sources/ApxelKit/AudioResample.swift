import AVFoundation
import Foundation

public enum AudioResampleError: Error, Equatable {
    case cannotRead(URL)
    case cannotWrite(URL)
    /// The converter could not be built for the source's rate and the target's.
    case noConverter(sourceRate: Double)
    /// The converter or a buffer refused partway.
    case failed(String)

    /// The system's own words for the failure, or a sentence of this app's own
    /// when the system gave none.
    public var message: String {
        switch self {
        case .cannotRead(let url):
            return "the audio at \(url.lastPathComponent) could not be read"
        case .cannotWrite(let url):
            return "the resampled audio could not be written to \(url.lastPathComponent)"
        case .noConverter(let rate):
            return "no converter from \(rate) Hz to \(AudioResample.targetRateHz) Hz mono"
        case .failed(let text): return text
        }
    }
}

/// Resamples the app's own audio to the shape the transcription family accepts:
/// one channel of 16-bit PCM at 16 kHz.
///
/// The family resamples nothing itself and refuses a WAV that is not at its rate
/// or that carries more than one channel, so the app converts before calling it.
/// Whisper consumes a WAV file and Omni consumes the same samples in memory.
public enum AudioResample {
    /// The rate the family's contract reports; the app resamples to it.
    public static let targetRateHz: Double = 16_000
    public static let targetChannels: AVAudioChannelCount = 1

    /// Writes `source` resampled to 16 kHz mono 16-bit PCM at `destination`.
    ///
    /// Throws when the file cannot be read, when no converter fits, or when the
    /// converter fails partway. A file already at the target shape is converted
    /// to the same shape, so one path handles every input.
    public static func toMono16k(source: URL, destination: URL) throws {
        try toMono16k(source: source, destination: destination, retry: false)
    }

    static func toMono16k(source: URL, destination: URL, retry: Bool) throws {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw AudioResampleError.cannotRead(source)
        }
        let targetFormat = try format(for: input)
        try? FileManager.default.removeItem(at: destination)
        let output: AVAudioFile
        do {
            output = try AVAudioFile(forWriting: destination, settings: targetFormat.settings,
                                     commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            throw AudioResampleError.cannotWrite(destination)
        }

        // Shift the utterance relative to the encoder's positional embeddings on
        // a recovery attempt. Keep every original sample and all trailing speech.
        if retry {
            guard let silence = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 3200),
                  let samples = silence.int16ChannelData?[0] else {
                throw AudioResampleError.cannotWrite(destination)
            }
            silence.frameLength = 3200
            samples.update(repeating: 0, count: 3200)
            try output.write(from: silence)
        }
        try convert(input, to: targetFormat) { buffer in
            do {
                try output.write(from: buffer)
            } catch {
                throw AudioResampleError.cannotWrite(destination)
            }
        }
    }

    /// Omni takes normalized floats. Keep the same PCM conversion as Whisper
    /// without writing and reopening an intermediate recording.
    public static func monoSamples(_ input: AVAudioFile, limit: Int) throws -> Data {
        let targetFormat = try format(for: input)
        var floats = [Float]()
        try convert(input, to: targetFormat) { buffer in
            try Task.checkCancellation()
            let count = Int(buffer.frameLength)
            guard let channel = buffer.int16ChannelData?[0], floats.count + count <= limit else {
                throw AudioResampleError.failed("Invalid or oversized audio")
            }
            for i in 0..<count { floats.append(Float(channel[i]) * (1.0 / 32768)) }
        }
        guard !floats.isEmpty else { throw AudioResampleError.failed("Empty audio") }
        return floats.withUnsafeBytes { Data($0) }
    }

    private static func format(for input: AVAudioFile) throws -> AVAudioFormat {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: targetRateHz,
                                         channels: targetChannels, interleaved: true) else {
            throw AudioResampleError.noConverter(sourceRate: input.processingFormat.sampleRate)
        }
        return format
    }

    private static func convert(_ input: AVAudioFile, to targetFormat: AVAudioFormat,
                                write: (AVAudioPCMBuffer) throws -> Void) throws {
        let sourceFormat = input.processingFormat
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AudioResampleError.noConverter(sourceRate: sourceFormat.sampleRate)
        }

        // One input chunk at a time, so a clip longer than memory still converts.
        // The output capacity covers the ratio for a whole chunk plus room for
        // the converter's own history.
        let inputChunk: AVAudioFrameCount = 32_768
        let ratio = targetRateHz / max(sourceFormat.sampleRate, 1)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunk),
              let outputBuffer = AVAudioPCMBuffer(
                  pcmFormat: targetFormat,
                  frameCapacity: AVAudioFrameCount(Double(inputChunk) * ratio) + 64) else {
            throw AudioResampleError.noConverter(sourceRate: sourceFormat.sampleRate)
        }

        var done = false
        var readFailure: Error?
        // A converter that neither consumes nor produces would loop forever; the
        // files here are seconds long, so a generous cap ends that instead of
        // hanging.
        var steps = 0
        while !done {
            steps += 1
            if steps > 100_000 {
                throw AudioResampleError.failed("the converter made no progress")
            }
            outputBuffer.frameLength = outputBuffer.frameCapacity
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error, withInputFrom: { _, outStatus in
                if done {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = input.length - input.framePosition
                if remaining <= 0 {
                    done = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let toRead = AVAudioFrameCount(min(Int64(inputChunk), remaining))
                do {
                    try input.read(into: inputBuffer, frameCount: toRead)
                } catch {
                    readFailure = error
                    done = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                inputBuffer.frameLength = toRead
                outStatus.pointee = .haveData
                return inputBuffer
            })
            if let readFailure {
                throw AudioResampleError.failed(readFailure.localizedDescription)
            }
            if status == .error {
                throw AudioResampleError.failed(error?.localizedDescription ?? "the converter failed")
            }
            if outputBuffer.frameLength > 0 {
                try write(outputBuffer)
            }
            if status == .endOfStream {
                done = true
            }
        }
    }
}
