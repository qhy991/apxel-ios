import ApxelKit
import AVFoundation
import Foundation
import ImageIO
import NaturalLanguage
import Observation
import os

/// Uses the iOS speech synthesizer, independent of the model and its weights.
@MainActor @Observable
final class OmniReader: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var current: ObjectIdentifier?
    var speaking: Bool { current != nil }

    func speak(_ text: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        if let language = NLLanguageRecognizer.dominantLanguage(for: text) {
            utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
        }
        current = ObjectIdentifier(utterance)
        synth.delegate = self
        synth.speak(utterance)
    }

    func stop() {
        current = nil
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    private nonisolated func finished(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            if self?.current == id { self?.current = nil }
        }
    }
}

struct OmniAnswer: Sendable {
    let text: String
    let tokens: Int
    let first: TimeInterval
    let elapsed: TimeInterval
}

#if APXEL_ENGINE
/// The C callback runs synchronously inside one engine thread call. Keep incomplete UTF-8
/// between tokens, and only publish a new full snapshot at most 20 times a second.
private final class OmniStream: @unchecked Sendable {
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let publish: @Sendable (String) -> Void
    let start = ProcessInfo.processInfo.systemUptime
    var first: Double?
    var previous = 0.0
    var bytes = Data()
    var count = 0

    init(_ publish: @escaping @Sendable (String) -> Void) { self.publish = publish }

    func append(_ piece: UnsafePointer<CChar>, _ n: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        if first == nil { first = now - start }
        count += 1
        bytes.append(Data(bytes: piece, count: n))
        if now - previous >= 0.05, let text = String(data: bytes, encoding: .utf8) {
            publish(text)
            previous = now
        }
    }
}
#endif

actor OmniMedia {
    func downsample(_ data: Data) throws -> Data {
        // Decode at the size we feed to the vision encoder. Respect camera orientation.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        var pixels = Data(count: 384 * 384 * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: 384, height: 384,
                    bitsPerComponent: 8, bytesPerRow: 384 * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            canvas.interpolationQuality = .high
            canvas.setFillColor(gray: 0.5, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 384, height: 384))
            let scale = 384.0 / CGFloat(max(thumb.width, thumb.height))
            let w = CGFloat(thumb.width) * scale, h = CGFloat(thumb.height) * scale
            canvas.draw(thumb, in: CGRect(x: (384 - w)/2, y: (384 - h)/2, width: w, height: h))
        }
        return pixels
    }

    func prepareAudio(_ file: URL) throws -> Data {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let audio = try AVAudioFile(forReading: file)
        guard audio.length > 0, Double(audio.length) / audio.processingFormat.sampleRate <= 30.05 else {
            throw EngineError.refused(word("Choose an audio clip up to 30 seconds long."))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try AudioResample.toMono16k(source: file, destination: url)
        let mono = try AVAudioFile(forReading: url)
        guard mono.length > 0, mono.length <= 480800,
              let buffer = AVAudioPCMBuffer(pcmFormat: mono.processingFormat, frameCapacity: AVAudioFrameCount(mono.length))
        else { throw CocoaError(.fileReadCorruptFile) }
        try mono.read(into: buffer)
        guard let channel = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        return Data(bytes: channel[0], count: Int(buffer.frameLength) * MemoryLayout<Float>.size)
    }
}

/// All pointer access, including destruction, is serialized by the shared engine thread.
final class OmniSession: @unchecked Sendable {
    #if APXEL_ENGINE
    private var pointer: OpaquePointer?
    #endif

    // Open on the same serial queue as ask and free. If preparation fails
    // the next explicit question retries and reports the normal load error.
    func prepare(on engine: ApxEngine, folder: URL) {
        #if APXEL_ENGINE
        guard let file = ModelManifest.lfm3Omni.file(.weights) else { return }
        (engine as? ApxEngineThread)?.onEngineThread { [self] in
            guard pointer == nil else { return }
            pointer = apx_omni_create()
            if apx_omni_prepare(pointer, folder.appendingPathComponent(file.path).path) != 0 {
                apx_omni_free(pointer)
                pointer = nil
            }
        }
        #endif
    }

    func releaseModel(on engine: ApxEngine) {
        #if APXEL_ENGINE
        (engine as? ApxEngineThread)?.onEngineThread { [self] in
            apx_omni_free(pointer)
            pointer = nil
        }
        #endif
    }

    func ask(on engine: ApxEngine, folder: URL, question: String, history: [[String]], photo: Data, sound: Data, limit: Int,
             publish: @escaping @Sendable (String) -> Void) async throws -> OmniAnswer {
        #if APXEL_ENGINE
        guard let engine = engine as? ApxEngineThread else { throw EngineError.unavailable }
        let stream = OmniStream(publish)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                engine.onEngineThread { [self] in
                    continuation.resume(with: Result {
                        try run(folder: folder, question: question, history: history, photo: photo,
                                sound: sound, limit: limit, stream: stream)
                    })
                }
            }
        } onCancel: {
            stream.cancelled.withLock { $0 = true }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    #if APXEL_ENGINE
    private func run(folder: URL, question: String, history: [[String]], photo: Data, sound: Data,
                     limit: Int, stream: OmniStream) throws -> OmniAnswer {
        guard !stream.cancelled.withLock({ $0 }) else { throw CancellationError() }
        let entry = ModelManifest.lfm3Omni
        guard let weights = entry.file(.weights), let projector = entry.file(.projector) else {
            throw EngineError.notOpen
        }
        if pointer == nil { pointer = apx_omni_create() }
        let context = String(decoding: try JSONEncoder().encode(history), as: UTF8.self)
        let code = photo.withUnsafeBytes { picture in
            sound.withUnsafeBytes { audio in
                apx_omni_ask_with_history(pointer, folder.appendingPathComponent(weights.path).path,
                             folder.appendingPathComponent(projector.path).path, question, context,
                             picture.bindMemory(to: UInt8.self).baseAddress, photo.count,
                             audio.bindMemory(to: UInt8.self).baseAddress, sound.count,
                             Int32(limit), { piece, n, raw in
                    guard let raw else { return false }
                    let output = Unmanaged<OmniStream>.fromOpaque(raw).takeUnretainedValue()
                    if output.cancelled.withLock({ $0 }) { return false }
                    if let piece {
                        output.append(piece, n)
                    }
                    return true
                }, Unmanaged.passUnretained(stream).toOpaque())
            }
        }
        switch code {
        case 0: break
        case 1: throw CancellationError()
        case 2:
            apx_omni_free(pointer)
            pointer = nil
            throw EngineError.refused(word("Omni could not load. Check the model files and available memory."))
        case 3: throw EngineError.refused(word("Unable to process the attachment. Try a different photo or audio clip."))
        case 4: throw EngineError.refused(word("Shorten the question or audio, and remove special model tokens."))
        default: throw EngineError.refused(word("Omni could not generate an answer."))
        }
        let result = String(decoding: stream.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw EngineError.refused(word("Omni could not generate an answer.")) }
        return OmniAnswer(text: result, tokens: stream.count, first: stream.first ?? 0,
                          elapsed: ProcessInfo.processInfo.systemUptime - stream.start)
    }
    #endif
}
