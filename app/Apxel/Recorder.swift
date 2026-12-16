import AVFoundation
import ApxelKit
import Observation

/// Own the session only during capture. The transcription pipeline handles
/// resampling the WAV, just as it does for synthesized speech.
@MainActor
@Observable
final class Recorder {
    private(set) var busy = false
    private(set) var recording = false
    private(set) var elapsed = 0
    private(set) var level: CGFloat = 0
    private(set) var failure: Failure?
    private var recorder: AVAudioRecorder?
    private var cancelled = false

    func stop() {
        recorder?.stop()
    }

    func cancel() {
        cancelled = true
        stop()
    }

    func record(seconds: Int, detectSpeech: Bool = false, holdToTalk: Bool = false,
                onPrefix: ((Data) -> Void)? = nil) async -> URL? {
        guard !busy, RecordingPlan.accepts(seconds) else { return nil }
        busy = true
        cancelled = false
        failure = nil
        elapsed = 0
        level = 0
        defer { busy = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            failure = .system(word("Allow microphone access for Apxel in Settings to record audio."))
            return nil
        }
        guard !cancelled, !Task.isCancelled else { return nil }
        let directory = detectSpeech ? FileManager.default.temporaryDirectory : SpeechRun.defaultDirectory()
        guard let name = AudioNaming.available(in: directory, source: .record),
              let plan = RecordingPlan(name: name, seconds: seconds, in: directory) else {
            failure = .system(word("Could not create a recording."))
            return nil
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            defer {
                recording = false
                recorder?.stop()
                recorder = nil
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
            let audio = try AVAudioRecorder(url: plan.url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: onPrefix == nil ? session.sampleRate : 16_000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            audio.isMeteringEnabled = detectSpeech
            var endpoint = SpeechEndpoint()
            recorder = audio
            guard audio.record(forDuration: Double(seconds)) else {
                throw CocoaError(.fileWriteUnknown)
            }
            recording = true
            var nextPrefix = 5.5
            while audio.isRecording {
                if detectSpeech {
                    audio.updateMeters()
                    let power = audio.averagePower(forChannel: 0)
                    let ended = endpoint.update(decibels: power)
                    if holdToTalk {
                        level = min(1, max(0, CGFloat(power + 55) / 40))
                    } else if ended || (!endpoint.started && audio.currentTime >= 8) {
                        audio.stop()
                        break
                    }
                }
                if let onPrefix, audio.currentTime >= nextPrefix {
                    nextPrefix += 5.12
                    let url = plan.url
                    let pcm = await Task.detached(priority: .utility) {
                        (try? Data(contentsOf: url)).flatMap(RecordingPrefix.samples)
                    }.value
                    if let pcm, audio.isRecording, !cancelled { onPrefix(pcm) }
                }
                elapsed = Int(audio.currentTime)
                try await Task.sleep(for: .milliseconds(100))
            }
            audio.stop()
            guard !cancelled, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: plan.url)
                return nil
            }
            if detectSpeech && !endpoint.started {
                try? FileManager.default.removeItem(at: plan.url)
                failure = .system(word("No speech detected. Try again closer to the microphone."))
                return nil
            }
            guard try AVAudioFile(forReading: plan.url).length > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return plan.url
        } catch {
            try? FileManager.default.removeItem(at: plan.url)
            if !cancelled && !Task.isCancelled { failure = Failure(error) }
            return nil
        }
    }
}
