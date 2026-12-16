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

/// Mono Float32 from the voice-processed input tap. Meter in fixed 100 ms
/// windows regardless of the hardware buffer size. Until the user speaks,
/// retain only half a second, including the three windows needed for onset.
public struct ReplyInterruption: Sendable {
    public let rate: Double
    public private(set) var started = false
    public private(set) var finished = false
    public private(set) var samples = Data()
    private var pending = Data()
    private var endpoint = SpeechEndpoint()
    private let window: Int
    private let limit: Int

    public init?(rate: Double) {
        guard (8_000...96_000).contains(rate) else { return nil }
        self.rate = rate
        window = Int(rate / 10) * 4
        limit = Int(rate * 30) * 4
    }

    public mutating func append(_ data: Data) {
        guard !finished, data.count % 4 == 0, data.count <= window * 10 else { return }
        pending.append(data)
        while pending.count >= window {
            let frame = pending.prefix(window)
            let power = frame.withUnsafeBytes { bytes -> Float in
                var sum: Float = 0
                for i in stride(from: 0, to: window, by: 4) {
                    let value = bytes.loadUnaligned(fromByteOffset: i, as: Float.self)
                    sum += value * value
                }
                return sum / Float(window / 4)
            }
            let db = power.isFinite ? 10 * log10(max(1e-9, power)) : -90
            // Require a louder onset during playback to reject residual echo.
            let ended = endpoint.update(decibels: !started && db < -32 ? -70 : db)
            samples.append(frame.prefix(limit - samples.count))
            pending.removeFirst(window)
            if !started && samples.count > window * 5 { samples.removeFirst(window) }
            started = endpoint.started
            if ended || samples.count >= limit {
                finished = true
                return
            }
        }
    }
}

/// One controller per automatic session. Scale the pause gradually while
/// the system stays warm. A single nominal reading restores normal pacing.
public struct AutomaticPacing: Sendable {
    private var warmSince: TimeInterval?
    public init() {}

    public mutating func delay(thermal: ProcessInfo.ThermalState, lowPower: Bool,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        let baseline = LiveInput.delay(thermal: thermal, lowPower: lowPower)
        guard thermal == .fair, let baseline else {
            warmSince = nil
            return baseline
        }
        let start = warmSince ?? now
        warmSince = start
        let extra = min(1.2, max(0, now - start - 20) / 50)
        return max(baseline, 1.2 + extra)
    }
}
