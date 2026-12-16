import Foundation

/// Reads an in-progress mono 16 kHz PCM16 WAV. AVAudioRecorder may finalize the
/// RIFF and data lengths only on stop. The final file is decoded independently.
public enum RecordingPrefix {
    public static func samples(_ bytes: Data) -> Data? {
        guard bytes.count >= 44, bytes.count <= 1_048_576 else { return nil }
        return bytes.withUnsafeBytes { raw -> Data? in
            func u16(_ i: Int) -> Int {
                Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt16.self)))
            }
            func u32(_ i: Int) -> Int { u16(i) + (u16(i + 2) << 16) }
            func tag(_ i: Int) -> String { String(decoding: raw[i..<(i+4)], as: UTF8.self) }
            guard tag(0) == "RIFF", tag(8) == "WAVE" else { return nil }
            var offset = 12
            var mono = false
            while offset + 8 <= raw.count {
                let name = tag(offset), size = u32(offset + 4)
                offset += 8
                if name == "fmt " {
                    guard size >= 16, offset + size <= raw.count else { return nil }
                    mono = u16(offset) == 1 && u16(offset + 2) == 1 && u32(offset + 4) == 16000
                        && u16(offset + 12) == 2 && u16(offset + 14) == 16
                } else if name == "data" && mono {
                    let count = min(480_000, (raw.count - offset) / 2)
                    guard count > 0 else { return nil }
                    var data = Data(count: count * 4)
                    data.withUnsafeMutableBytes { buffer in
                        let out = buffer.bindMemory(to: Float.self)
                        for i in 0..<count {
                            out[i] = Float(Int16(truncatingIfNeeded: u16(offset + i * 2))) / 32768
                        }
                    }
                    return data
                }
                offset += size + (size & 1)
            }
            return nil
        }
    }
}
