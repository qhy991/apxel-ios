import Foundation

/// min, median and max of what was measured, with how many samples there were.
/// Nil for no samples: there is no distribution of nothing.
public struct Distribution: Sendable, Hashable {
    public let count: Int
    public let minimum: Double
    public let median: Double
    public let maximum: Double

    public init?(_ samples: [Double]) {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        count = sorted.count
        minimum = sorted[0]
        maximum = sorted[sorted.count - 1]
        let middle = sorted.count / 2
        median = sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }
}

/// The steady decode rate of one run, by the definition `probe-steady.py` uses:
/// the intervals `stamp[i] - stamp[i-1]` for `i = 2 .. N-2`.
///
/// Three things are left out, each for a stated reason:
/// - the first token, whose time is the TTFT and not a decode step;
/// - the first decode step, which the forward and sync arms take more slowly
///   on the first call of a process than on later ones;
/// - the last interval, which the overlapping arm does not wait for.
///
/// A rate without its step count is not printed, so the step count is part of
/// the value.
public struct SteadyRate: Sendable, Hashable {
    public let steps: Int
    public let tokensGenerated: Int
    public let windowMs: Double
    public let tokensPerSecond: Double
    public let medianStepMs: Double
    public let minimumStepMs: Double
    public let maximumStepMs: Double

    /// Nil when the stamps cannot give the definition: fewer than four tokens,
    /// or a window of no time.
    public init?(stampsMs: [Double]) {
        guard stampsMs.count >= 4 else { return nil }
        let intervals = (2 ..< stampsMs.count - 1).map { stampsMs[$0] - stampsMs[$0 - 1] }
        let window = stampsMs[stampsMs.count - 2] - stampsMs[1]
        guard window > 0, let steps = Distribution(intervals) else { return nil }
        self.steps = intervals.count
        tokensGenerated = stampsMs.count
        windowMs = window
        tokensPerSecond = Double(intervals.count) / (window / 1000)
        medianStepMs = steps.median
        minimumStepMs = steps.minimum
        maximumStepMs = steps.maximum
    }
}

/// One arm's token ids, for the consistency check.
public struct ArmIds: Sendable, Hashable {
    public let arm: DecodeArm
    public let ids: [UInt32]

    public init(arm: DecodeArm, ids: [UInt32]) {
        self.arm = arm
        self.ids = ids
    }
}

/// Where two arms' token ids first differ.
public struct ArmDifference: Sendable, Hashable {
    public let arm: DecodeArm
    public let other: DecodeArm
    public let index: Int
    /// What each arm produced at `index`. Nil when that arm had no token there.
    public let left: UInt32?
    public let right: UInt32?

    /// The difference in English, for a report or a log line.
    public var logText: String {
        "\(arm.name) and \(other.name) differ at index \(index): "
            + "\(left.map(String.init) ?? "no token") against \(right.map(String.init) ?? "no token")"
    }
}

/// Whether the arms produced the same token ids, and whether those match a
/// reference capture when one is given.
public struct ArmIdentity: Sendable, Hashable {
    public let runs: [ArmIds]
    public let identical: Bool
    /// The first difference, or nil when every arm produced the same ids.
    public let difference: ArmDifference?
    /// Nil when no reference was given.
    public let matchesReference: Bool?

    public static func compare(_ runs: [ArmIds], reference: [UInt32]?) -> ArmIdentity {
        var difference: ArmDifference?
        outer: for other in runs.dropFirst() {
            guard let first = runs.first else { break }
            for index in 0 ..< max(first.ids.count, other.ids.count) {
                let left = index < first.ids.count ? first.ids[index] : nil
                let right = index < other.ids.count ? other.ids[index] : nil
                if left != right {
                    difference = ArmDifference(arm: first.arm, other: other.arm, index: index, left: left, right: right)
                    break outer
                }
            }
        }
        let matches = reference.map { reference in runs.allSatisfy { $0.ids == reference } }
        return ArmIdentity(runs: runs, identical: difference == nil && runs.count > 1,
                           difference: difference, matchesReference: matches)
    }
}

/// The prompt and the greedy continuation that the llama.cpp reference capture
/// and the phone's first arm run agree on.
///
public enum ReferenceCapture {
    public static let promptText = "用一句话解释什么是混合专家（MoE）模型。"
    public static let promptIds: [UInt32] = [
        0, 130072, 8448, 220, 1066, 49667, 12778, 42013, 27085, 19737, 1649,
        16014, 58, 1519, 18086, 396, 130073, 220, 130072, 130071, 220,
    ]
    public static let greedyIds: [UInt32] = [
        8, 220, 2839, 4290, 15343, 44338, 396, 13656, 2210, 574, 1066, 49667,
        12778, 42013, 27085, 19737, 1649, 16014, 58, 1519, 18086, 3018, 4290, 49667,
    ]
    public static let tokens = 24
}

/// What the kernel counted as read from disk during one engine call.
///
/// The rate is bytes as the kernel counts them over wall seconds. It is not a
/// drive benchmark: it says how much the decode pulled from storage, not how
/// fast the storage could go.
public struct FlashRead: Sendable, Hashable {
    public let bytes: Int64
    public let seconds: Double
    public let bytesPerSecond: Double

    public init?(before: ProcessCounters?, after: ProcessCounters?, seconds: Double) {
        guard let before, let after, seconds > 0 else { return nil }
        bytes = after.diskBytesRead - before.diskBytesRead
        self.seconds = seconds
        bytesPerSecond = Double(bytes) / seconds
    }

    public var source: String { "rusage_info_v4.ri_diskio_bytesread, before and after the call" }
}

/// Time to first token, split by what the call was.
///
/// "Cold" here means the first engine call after the model was opened in this
/// launch. Whether the page cache held the file is not measured by the app, so
/// the screen says which it is; the cold-start protocol that restarts the
/// process N times is a script, not this panel.
public struct TtftSeries: Sendable, Hashable {
    public struct Sample: Sendable, Hashable {
        public let milliseconds: Double
        public let firstCallAfterOpen: Bool
        public let arm: DecodeArm

        public init(milliseconds: Double, firstCallAfterOpen: Bool, arm: DecodeArm) {
            self.milliseconds = milliseconds
            self.firstCallAfterOpen = firstCallAfterOpen
            self.arm = arm
        }
    }

    public private(set) var samples: [Sample] = []

    public init() {}

    public mutating func add(_ sample: Sample) {
        samples.append(sample)
    }

    public func cold(arm: DecodeArm? = nil) -> Distribution? {
        Distribution(samples.filter { $0.firstCallAfterOpen && (arm == nil || $0.arm == arm) }.map(\.milliseconds))
    }

    public func warm(arm: DecodeArm? = nil) -> Distribution? {
        Distribution(samples.filter { !$0.firstCallAfterOpen && (arm == nil || $0.arm == arm) }.map(\.milliseconds))
    }
}
