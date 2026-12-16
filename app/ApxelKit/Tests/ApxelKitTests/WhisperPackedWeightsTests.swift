import Foundation
import Testing
@testable import ApxelKit

@Suite("Whisper packed weights")
struct WhisperPackedWeightsTests {
    @Test func reconstructsLowNibblesAndRoundedAttentionScaling() throws {
        // Scale 0.5, bias -2, repeating codes 1, 14. The next group has a negative scale.
        var data = Data([0, 56, 0, 192] + Array(repeating: UInt8(0xe1), count: 32))
        data.append(contentsOf: [0, 188, 0, 60] + Array(repeating: UInt8(0x10), count: 32))
        for scaled in [false, true] {
            let result = try WhisperPackedWeights.expand(data, scaled: scaled)
            let values = result.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
            let factor: Float16 = scaled ? 0.3535533905932738 : 1
            #expect(values.count == 128)
            #expect(values[0] == -1.5 * factor)
            #expect(values[63] == 5 * factor)
            #expect(values[64] == factor)
            #expect(values[127] == 0)
        }
    }

    @Test func rejectsInvalidChunksAndOutOfBoundsLayout() throws {
        for data in [Data(), Data(count: 35), Data(count: 36 * 8193), Data([0, 124] + Array(repeating: 0, count: 34))] {
            #expect(throws: CocoaError.self) { try WhisperPackedWeights.expand(data, scaled: false) }
        }
        let matrices = (0..<192).map { i in
            WhisperPackedWeights.Matrix(literal: 0, groups: i % 6 >= 4 ? 102400 : 25600, scaled: false)
        }
        func layout(_ length: Int) -> WhisperPackedWeights {
            .init(version: 1, sha256: String(repeating: "0", count: 64), matrices: matrices, trailing: length)
        }
        let expected = 9_830_400 * 36
        try layout(0).validate(payloadBytes: expected)
        #expect(throws: CocoaError.self) { try layout(-1).validate(payloadBytes: expected - 1) }
        #expect(throws: CocoaError.self) { try layout(.max).validate(payloadBytes: expected) }
        #expect(throws: CocoaError.self) { try layout(0).validate(payloadBytes: expected - 1) }
    }
}
