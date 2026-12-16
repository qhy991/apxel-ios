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

    @Test func sampleBoundaryMustMatchBothTensors() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func positions(_ samples: Int?, mel: Float16 = 1, reference: Float16 = -2) throws -> Int? {
            if let samples {
                // SHA-256 of the two little-endian FP16 values 1, -2.
                let sha = "0c82e2008d4b1c37a2604f1dee0db584daf39b6ab140aaa834d3eac1df0b9458"
                let json = #"{"samples16k":\#(samples),"tensorSHA256":"\#(sha)"}"#
                try Data(json.utf8).write(to: folder.appendingPathComponent("sample.json"))
            }
            return try WhisperEncoderBenchmark.Sample.positions(in: folder, mel: [mel], reference: [reference], steps: 2)
        }
        #expect(try positions(nil) == nil)
        #expect(try positions(320) == 1)
        #expect(try positions(321) == 2)
        #expect(throws: CocoaError.self) { try positions(0) }
        #expect(throws: CocoaError.self) { try positions(641) }
        #expect(throws: CocoaError.self) { try positions(320, mel: 2) }
        #expect(throws: CocoaError.self) { try positions(320, reference: 2) }
    }

    @Test func separatesPaddingWithoutDroppingItFromTotal() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let out = try MLMultiArray(shape: [1, 1280, 1, 2], dataType: .float16)
        let ref = [Float16](repeating: 1, count: 2560)
        out.withUnsafeMutableBytes { raw, _ in
            ref.withUnsafeBytes { raw.copyMemory(from: $0) }
            for i in 0..<1280 { raw.bindMemory(to: Float16.self)[2 * i + 1] = 2 }
        }
        let split = try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2, recordingPositions: 1)
        #expect(split.recording == 0)
        #expect(split.padding == 1)
        #expect(split.total == 0.5.squareRoot())
        let full = try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2, recordingPositions: 2)
        #expect(full.recording == split.total && full.padding == nil)
        let legacy = try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2)
        #expect(legacy.total == split.total && legacy.recording == nil && legacy.padding == nil)
        #expect(throws: CocoaError.self) {
            try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2, recordingPositions: 3)
        }
    }

    @Test func comparesTheCorrectAxesAndRefusesInvalidOutput() throws {
        guard #available(macOS 14.4, iOS 17.4, *) else { return }
        let out = try MLMultiArray(shape: [1, 1280, 1, 2], dataType: .float16)
        var ref = [Float16](repeating: 0, count: 2560)
        ref[17] = 2
        out.withUnsafeMutableBytes { raw, _ in
            ref.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        #expect(try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2).total == 0)
        ref[17] = 4
        #expect(try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2).total == 0.5)
        #expect(throws: CocoaError.self) {
            try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 1)
        }
        ref[17] = 0
        #expect(throws: CocoaError.self) {
            try WhisperEncoderBenchmark.errors(out, reference: ref, steps: 2)
        }
    }
}
