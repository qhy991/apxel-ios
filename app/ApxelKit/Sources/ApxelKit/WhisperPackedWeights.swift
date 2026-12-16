import CryptoKit
import Foundation

/// Decoder for scripts/whisper_pack.py. Matrices are stored in groups of 64
/// affine Q4 values. All other bytes are opaque literals from the exporter.
struct WhisperPackedWeights: Decodable {
    struct Matrix: Decodable {
        let literal: Int
        let groups: Int
        let scaled: Bool
    }

    let version: Int
    let sha256: String
    let matrices: [Matrix]
    let trailing: Int

    static func expand(_ data: Data, scaled: Bool) throws -> Data {
        guard !data.isEmpty, data.count.isMultiple(of: 36), data.count <= 36 * 8192 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count = data.count / 36
        var result = Data(count: count * 128)
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            try result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                let values = output.bindMemory(to: Float16.self)
                let factor = Float(Float16(0.3535533905932738)) // 64^(-1/4), rounded as in Whisper
                for i in 0..<count {
                    let base = 36 * i
                    let scale = Float(Float16(bitPattern: input.loadUnaligned(fromByteOffset: base, as: UInt16.self)))
                    let bias = Float(Float16(bitPattern: input.loadUnaligned(fromByteOffset: base + 2, as: UInt16.self)))
                    guard scale.isFinite, bias.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                    for j in 0..<32 {
                        let byte = input[base + 4 + j]
                        let a = Float16(Float(byte & 15) * scale + bias)
                        let b = Float16(Float(byte >> 4) * scale + bias)
                        values[64 * i + 2 * j] = scaled ? Float16(Float(a) * factor) : a
                        values[64 * i + 2 * j + 1] = scaled ? Float16(Float(b) * factor) : b
                    }
                }
            }
        }
        return result
    }

    func validate(payloadBytes: Int) throws {
        guard version == 1, sha256.count == 64, matrices.count == 192,
              (0...(32 << 20)).contains(trailing) else { throw CocoaError(.fileReadCorruptFile) }
        var literals = trailing
        var groups = 0
        for item in matrices {
            guard (0...(32 << 20)).contains(item.literal), [25600, 102400].contains(item.groups) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            literals += item.literal
            groups += item.groups
        }
        guard literals <= 64 << 20, groups == 9_830_400, payloadBytes == literals + groups * 36 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    static func restore(from source: URL, to package: URL) throws {
        let manager = FileManager.default
        let layout = source.appendingPathComponent("layout.json")
        let payload = source.appendingPathComponent("payload.bin")
        guard let length = try layout.resourceValues(forKeys: [.fileSizeKey]).fileSize, length <= 65536,
              let bytes = try payload.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let archive = try JSONDecoder().decode(Self.self, from: Data(contentsOf: layout))
        try archive.validate(payloadBytes: bytes)
        let root = package.appendingPathComponent("Data/com.apple.CoreML")
        let folder = root.appendingPathComponent("weights")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, target) in [("Manifest.json", package), ("model.mlmodel", root)] {
            try manager.copyItem(at: source.appendingPathComponent(file), to: target.appendingPathComponent(file))
        }
        let weight = folder.appendingPathComponent("weight.bin")
        guard manager.createFile(atPath: weight.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let reader = try FileHandle(forReadingFrom: payload)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: weight)
        defer { try? writer.close() }
        var digest = SHA256()
        func transfer(_ count: Int, scaled: Bool? = nil) throws {
            var remaining = count
            while remaining > 0 {
                try Task.checkCancellation()
                let n = min(remaining, scaled == nil ? 1 << 20 : 36 * 8192)
                try autoreleasepool {
                    guard let chunk = try reader.read(upToCount: n), chunk.count == n else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let restored = try scaled.map { try expand(chunk, scaled: $0) } ?? chunk
                    digest.update(data: restored)
                    try writer.write(contentsOf: restored)
                }
                remaining -= n
            }
        }
        for item in archive.matrices {
            try transfer(item.literal)
            try transfer(item.groups * 36, scaled: item.scaled)
        }
        try transfer(archive.trailing)
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == archive.sha256 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}
