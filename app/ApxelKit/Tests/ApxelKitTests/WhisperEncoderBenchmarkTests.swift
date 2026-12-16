import CoreML
import Foundation
import Testing
@testable import ApxelKit

@Suite("Whisper encoder profiling")
struct WhisperEncoderBenchmarkTests {
    @Test func cachedGraphTracksWeightsProgramAndOS() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = root.appendingPathComponent("Data/com.apple.CoreML")
        let weights = model.appendingPathComponent("weights/weight.bin")
        try FileManager.default.createDirectory(at: weights.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("Manifest.json"))
        try Data([2]).write(to: model.appendingPathComponent("model.mlmodel"))
        try Data([3]).write(to: weights)
        let first = try WhisperEncoderBenchmark.cacheKey(source: root, system: "A")
        #expect(try WhisperEncoderBenchmark.cacheKey(source: root, system: "A") == first)
        #expect(try WhisperEncoderBenchmark.cacheKey(source: root, system: "B") != first)
        try Data([4]).write(to: weights)
        let second = try WhisperEncoderBenchmark.cacheKey(source: root, system: "A")
        #expect(second != first)
        try Data([5]).write(to: model.appendingPathComponent("model.mlmodel"))
        #expect(try WhisperEncoderBenchmark.cacheKey(source: root, system: "A") != second)
    }

    @Test func validatesInputBeforeLoadingCoreML() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([0, 60, 0, 192]).write(to: file)
        #expect(try WhisperEncoderBenchmark.readTensor(file, elements: 2) == [1, -2])
        #expect(throws: CocoaError.self) { try WhisperEncoderBenchmark.readTensor(file, elements: 1) }
        try Data([0, 124]).write(to: file)
        #expect(throws: CocoaError.self) { try WhisperEncoderBenchmark.readTensor(file, elements: 1) }
    }

    @Test func comparesTheCorrectAxesAndRefusesInvalidOutput() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let out = try MLMultiArray(shape: [1, 1280, 1, 2], dataType: .float16)
        var ref = [Float16](repeating: 0, count: 2560)
        ref[17] = 2
        out.withUnsafeMutableBytes { raw, _ in
            ref.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        #expect(try WhisperEncoderBenchmark.relativeError(out, reference: ref, steps: 2) == 0)
        ref[17] = 4
        #expect(try WhisperEncoderBenchmark.relativeError(out, reference: ref, steps: 2) == 0.5)
        #expect(throws: CocoaError.self) {
            try WhisperEncoderBenchmark.relativeError(out, reference: ref, steps: 1)
        }
        ref[17] = 0
        #expect(throws: CocoaError.self) {
            try WhisperEncoderBenchmark.relativeError(out, reference: ref, steps: 2)
        }
    }
}
