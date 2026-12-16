import Foundation

/// A meter sample is taken every 100 ms. Ignore single transients and
/// allow short pauses inside a phrase. Silence never triggers a question.
public struct SpeechEndpoint: Sendable {
    public private(set) var started = false
    private var consecutive = 0
    private var quiet = 0
    private var floor: Float = -65
    public init() {}

    public mutating func update(decibels: Float) -> Bool {
        guard decibels.isFinite else { return false }
        let threshold = max(-44, min(-28, floor + 12))
        if !started {
            if decibels > threshold {
                consecutive += 1
                started = consecutive >= 3
            } else {
                consecutive = 0
                floor = 0.88 * floor + 0.12 * max(-80, decibels)
            }
        } else {
            quiet = decibels < threshold - 4 ? quiet + 1 : 0
        }
        return quiet >= 10
    }
}

public enum LiveInput {
    /// Compare a 64 x 64 RGB grid against the last *described* frame.
    /// Ignore minor JPEG changes. Small movements can accumulate over time.
    public static func changed(_ current: Data, since previous: Data) -> Bool {
        guard current.count == 256 * 256 * 4, previous.count == current.count else { return true }
        return current.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            previous.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                var changed = 0
                for y in stride(from: 2, to: 256, by: 4) {
                    for x in stride(from: 2, to: 256, by: 4) {
                        let i = (y * 256 + x) * 4
                        let diff = abs(Int(a[i]) - Int(b[i])) + abs(Int(a[i+1]) - Int(b[i+1]))
                            + abs(Int(a[i+2]) - Int(b[i+2]))
                        if diff > 60 { changed += 1 }
                        if changed >= 82 { return true }
                    }
                }
                return false
            }
        }
    }

    /// Delay between automatic requests. Explicit questions are never delayed.
    public static func delay(thermal: ProcessInfo.ThermalState, lowPower: Bool) -> TimeInterval? {
        switch thermal {
        case .nominal: return lowPower ? 2 : 0.4
        case .fair: return lowPower ? 3 : 1.2
        default: return nil
        }
    }
}
