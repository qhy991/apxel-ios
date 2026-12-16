import ApxelKit
import Foundation
import Vision
import os

actor AssistantMedia {
    private let media = OmniMedia()
    private let session = OmniSession()

    func readImage(_ data: Data) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        request.customWords = ["评审", "评审会", "复盘", "例会", "周会", "晨会", "路演", "面试", "预约", "截止", "提醒"]
        try VisionOCR.perform(request, on: VNImageRequestHandler(data: data))
        let text = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        guard let text, !text.isEmpty else { throw EngineError.refused(word("No text found in this image.")) }
        return text
    }

    func readAudio(_ file: URL, engine: ApxEngine, store: ModelStore, entry: ModelEntry) async throws -> String {
        try await readCommand(file, engine: engine, store: store, entry: entry, recover: false).text
    }

    func readCommand(_ file: URL, engine: ApxEngine, store: ModelStore, entry: ModelEntry,
                     recover: Bool = true) async throws -> VoiceCommand.Transcript {
        let log = OSSignposter(subsystem: "org.apxel.inference", category: "Assistant")
        let interval = log.beginInterval("Voice transcription", id: log.makeSignpostID(), "\(entry.id, privacy: .public)")
        defer { log.endInterval("Voice transcription", interval) }
        if entry.purpose == .omni {
            let samples = try await media.prepareAudio(file)
            try Task.checkCancellation()
            defer { session.releaseModel(on: engine) }
            let answer = try await session.ask(on: engine, folder: store.home(entry),
                question: "", history: [], photo: Data(), sound: samples, limit: 128,
                asr: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .chinese : .english) { _ in }
            return VoiceCommand.Transcript(answer.text, complete: answer.tokens < 128)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let plan = TranscriptionPlan(name: "assistant", wav: file) else { throw EngineError.unavailable }
        let run = TranscriptionRun(engine: engine, store: store, entry: entry, plan: plan, directory: directory)
        return try await run.voiceCommand(constrained: {
            let process = ProcessInfo.processInfo
            return !recover || process.isLowPowerModeEnabled ||
                process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue ||
                os_proc_available_memory() < (768 << 20)
        }, emptyMessage: word("No speech detected. Try again closer to the microphone."))
    }
}
