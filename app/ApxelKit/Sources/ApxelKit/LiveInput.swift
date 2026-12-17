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

/// A running, bounded mono Float32 input. A turn closes on a relative fall
/// in energy so a fan or traffic need not go completely quiet between turns.
public struct CallSpeech: Sendable {
    public enum Event: Sendable {
        case began
        case utterance(Data)
    }

    public let rate: Double
    private let window: Int
    private var pending = Data()
    private var samples = Data()
    private var floor: Float = -46
    private var peak: Float = -90
    private var voiced = 0
    private var quiet = 0
    private var active = false

    public init?(rate: Double) {
        guard (8000...96000).contains(rate) else { return nil }
        self.rate = rate
        window = Int(rate / 50) * MemoryLayout<Float>.size
    }

    public mutating func append(_ buffer: Data, playing: Bool) -> [Event] {
        guard !buffer.isEmpty, buffer.count.isMultiple(of: 4), buffer.count <= window * 50 else { return [] }
        pending.append(buffer)
        var events: [Event] = []
        while pending.count >= window {
            let frame = pending.prefix(window)
            let energy = frame.withUnsafeBytes { bytes -> Float in
                var sum: Float = 0
                for i in stride(from: 0, to: window, by: 4) {
                    let value = bytes.loadUnaligned(fromByteOffset: i, as: Float.self)
                    sum += value * value
                }
                return sum / Float(window / 4)
            }
            let db = energy.isFinite ? 10 * log10(max(energy, 1e-9)) : -90
            samples.append(frame)
            pending.removeFirst(window)
            if !active {
                // Preserve 360 ms of pre-roll, including the onset detector's windows.
                if samples.count > 18 * window { samples.removeFirst(window) }
                let gate = max(playing ? -32 : -48, min(-26, floor + 10))
                if db > gate {
                    voiced += 1
                    peak = max(peak, db)
                } else {
                    voiced = 0
                    peak = -90
                    if !playing { floor += (max(-80, db) - floor) * 0.08 }
                }
                if voiced >= (playing ? 9 : 5) {
                    active = true
                    events.append(.began)
                }
            } else {
                let gate = min(-28, max(-53, floor + 6, peak - 14))
                if db < gate {
                    quiet += 1
                } else {
                    peak = max(peak - 0.12, db)
                    quiet = 0
                }
                // Keep 120 ms of trailing audio for ASR, but omit most of the wait.
                if quiet >= 28 || samples.count >= window * 1499 {
                    let tail = max(0, quiet - 6) * window
                    events.append(.utterance(Data(samples.dropLast(tail))))
                    samples = Data()
                    active = false
                    voiced = 0
                    peak = -90
                    quiet = 0
                }
            }
        }
        return events
    }
}
