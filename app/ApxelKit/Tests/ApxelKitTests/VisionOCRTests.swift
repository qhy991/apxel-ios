import Testing
import Vision
@testable import ApxelKit

@Suite("Vision OCR scheduling")
struct VisionOCRTests {
    @Test func defaultAndUnsupported() throws {
        var assignments = [Bool]()
        let system = try VisionOCR.route(.system, available: true) { assignments.append($0) }
        let unsupported = try VisionOCR.route(.ane, available: false) { assignments.append($0) }
        let requested = try VisionOCR.route(.ane, available: true) { assignments.append($0) }
        #expect(system == .system && unsupported == .unsupported && requested == .requestedANE)
        #expect(assignments == [false, false, true])
    }

    @Test func retryOnlyForDeviceErrors() throws {
        for code in [VNErrorCode.unsupportedComputeStage, .unsupportedComputeDevice] {
            var calls = [Bool]()
            let result = try VisionOCR.route(.ane, available: true) { useANE in
                calls.append(useANE)
                if useANE { throw NSError(domain: VNErrorDomain, code: code.rawValue) }
            }
            #expect(result == .fallback && calls == [true, false])
        }
        var count = 0
        #expect(throws: NSError.self) {
            try VisionOCR.route(.ane, available: true) { _ in
                count += 1
                throw NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue)
            }
        }
        #expect(count == 1)
    }

    @Test func retryIsBounded() {
        var count = 0
        #expect(throws: NSError.self) {
            try VisionOCR.route(.ane, available: true) { _ in
                count += 1
                throw NSError(domain: VNErrorDomain, code: VNErrorCode.unsupportedComputeDevice.rawValue)
            }
        }
        #expect(count == 2)
    }
}
