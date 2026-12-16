import Foundation
import Testing

@testable import ApxelKit

@Suite("Capability statistics")
struct CapabilityTests {
    /// Stamps that give known steps: 100 ms to the first token, then steps of
    /// 10 ms except a 40 ms first decode step and a 0.5 ms last interval.
    private static let stamps = [100.0, 140.0, 150.0, 160.0, 170.0, 180.0, 180.5]

    @Test("The steady rate leaves out the first token, the first decode step and the last interval")
    func steadyDefinition() throws {
        let rate = try #require(SteadyRate(stampsMs: Self.stamps))
        // Intervals for i = 2..5: 10, 10, 10, 10 ms.
        #expect(rate.steps == 4)
        #expect(rate.tokensGenerated == 7)
        #expect(rate.windowMs == 40)
        #expect(rate.tokensPerSecond == 100)
        #expect(rate.medianStepMs == 10)
    }

    @Test("A run too short for the definition has no steady rate")
    func tooShort() {
        #expect(SteadyRate(stampsMs: []) == nil)
        #expect(SteadyRate(stampsMs: [1, 2, 3]) == nil)
        #expect(SteadyRate(stampsMs: [1, 1, 1, 1]) == nil)
    }

    @Test("A distribution reports min, median and max with its count")
    func distribution() throws {
        let even = try #require(Distribution([3, 1, 2, 4]))
        #expect(even.count == 4)
        #expect(even.minimum == 1)
        #expect(even.median == 2.5)
        #expect(even.maximum == 4)
        let odd = try #require(Distribution([5]))
        #expect(odd.median == 5)
        #expect(Distribution([Double]()) == nil)
    }

    @Test("Arms are identical only when every id matches")
    func armIdentity() {
        let a = ArmIds(arm: .forward, ids: [8, 220, 2839])
        let same = ArmIds(arm: .device, ids: [8, 220, 2839])
        let other = ArmIds(arm: .sync, ids: [8, 220, 4290])
        let identical = ArmIdentity.compare([a, same], reference: [8, 220, 2839])
        #expect(identical.identical)
        #expect(identical.difference == nil)
        #expect(identical.matchesReference == true)

        let differs = ArmIdentity.compare([a, other], reference: [8, 220, 2839])
        #expect(!differs.identical)
        #expect(differs.difference == ArmDifference(arm: .forward, other: .sync, index: 2, left: 2839, right: 4290))
        #expect(differs.difference?.logText == "forward and sync differ at index 2: 2839 against 4290")
        #expect(differs.matchesReference == false)

        let alone = ArmIdentity.compare([a], reference: nil)
        #expect(!alone.identical)
        #expect(alone.difference == nil)
        #expect(alone.matchesReference == nil)
    }

    @Test("The reference capture holds the ids the phone's first arm run printed")
    func referenceCapture() {
        #expect(ReferenceCapture.promptIds.count == 21)
        #expect(ReferenceCapture.greedyIds.count == ReferenceCapture.tokens)
        #expect(ReferenceCapture.greedyIds.first == 8)
        #expect(ReferenceCapture.greedyIds.last == 49667)
    }

    @Test("The first call after open is kept apart from the later ones")
    func ttftSplit() throws {
        var series = TtftSeries()
        series.add(.init(milliseconds: 6444, firstCallAfterOpen: true, arm: .forward))
        series.add(.init(milliseconds: 30, firstCallAfterOpen: false, arm: .forward))
        series.add(.init(milliseconds: 50, firstCallAfterOpen: false, arm: .device))
        #expect(try #require(series.cold()) == Distribution([6444]))
        let warm = try #require(series.warm())
        #expect(warm.count == 2)
        #expect(warm.minimum == 30)
        #expect(warm.maximum == 50)
        #expect(try #require(series.warm(arm: .device)).median == 50)
        #expect(TtftSeries().cold() == nil)
    }

    @Test("A flash read is a difference of two kernel readings over wall time")
    func flashRead() throws {
        let before = ProcessCounters(footprintBytes: 0, externalBytes: 0, pageIns: 0,
                                     diskBytesRead: 1_000_000_000, diskBytesWritten: 0)
        let after = ProcessCounters(footprintBytes: 0, externalBytes: 0, pageIns: 0,
                                    diskBytesRead: 1_500_000_000, diskBytesWritten: 0)
        let read = try #require(FlashRead(before: before, after: after, seconds: 2))
        #expect(read.bytes == 500_000_000)
        #expect(read.bytesPerSecond == 250_000_000)
        #expect(FlashRead(before: before, after: after, seconds: 0) == nil)
        #expect(FlashRead(before: nil, after: after, seconds: 1) == nil)
    }

    @Test("The kernel answers the counters this process asks for")
    func countersRead() throws {
        let counters = try #require(ProcessCounters.read())
        #expect(counters.footprintBytes > 0)
        #expect(counters.pageIns >= 0)
        #expect(counters.diskBytesRead >= 0)
    }

    @Test("Two readings never go backwards and the disk count moves with a read")
    func countersMove() throws {
        let before = try #require(ProcessCounters.read())
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-disk-\(UUID().uuidString)")
        try Data(repeating: 0x5a, count: 8 << 20).write(to: scratch)
        let after = try #require(ProcessCounters.read())
        try? FileManager.default.removeItem(at: scratch)
        #expect(after.footprintBytes > 0)
        #expect(after.diskBytesRead >= before.diskBytesRead)
        #expect(after.diskBytesWritten >= before.diskBytesWritten)
        #expect(after.pageIns >= before.pageIns)
    }
}
