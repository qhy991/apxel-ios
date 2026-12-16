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
        let log = OSSignposter(subsystem: "org.apxel.inference", category: "Assistant")
        let interval = log.beginInterval("Voice transcription", id: log.makeSignpostID(), "\(entry.id, privacy: .public)")
        defer { log.endInterval("Voice transcription", interval) }
        if entry.purpose == .omni {
            let samples = try await media.prepareAudio(file)
            try Task.checkCancellation()
            defer { session.releaseModel(on: engine) }
            return try await session.transcribeTurn(on: engine, folder: store.home(entry), audio: samples,
                language: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .chinese : .english)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let plan = TranscriptionPlan(name: "assistant", wav: file) else { throw EngineError.unavailable }
        let result = await TranscriptionRun(engine: engine, store: store, entry: entry,
                                            plan: plan, directory: directory).run()
        guard let text = result.text, !text.isEmpty else {
            throw EngineError.refused(result.status.reason ?? word("No speech detected. Try again closer to the microphone."))
        }
        return text
    }
}
