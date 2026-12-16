import CryptoKit
import Foundation

/// SHA-256 of a file, read in fixed-size chunks so that a 6.35 GiB model never
/// sits in memory. CryptoKit is part of the system on both platforms the
/// package builds for.
public enum FileDigest {
    public static let chunkBytes = 4 * 1024 * 1024

    /// Hashes the file at `url`. `progress` is called with the bytes hashed so
    /// far, once per chunk.
    public static func sha256(of url: URL, progress: (Int64) -> Void = { _ in }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var done: Int64 = 0
        var more = true
        while more {
            try Task.checkCancellation()
            try autoreleasepool {
                // A read at end of file returns nil, which is what ends the loop.
                guard let chunk = try handle.read(upToCount: chunkBytes), !chunk.isEmpty else {
                    more = false
                    return
                }
                hasher.update(data: chunk)
                done += Int64(chunk.count)
                progress(done)
            }
        }
        return hasher.finalize().hexString
    }

    /// The size the file system reports, or nil when there is no such file.
    public static func size(of url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// Checks one file against what the manifest expects. `path` is the name
    /// the manifest gave the file, which is the name the report uses: the last
    /// component of a nested path names nothing by itself.
    public static func report(for url: URL, path: String, expectedBytes: Int64, expectedSha256: String,
                              progress: (Int64) -> Void = { _ in }) throws -> DigestReport {
        let actualBytes = size(of: url) ?? -1
        // A file whose size is wrong is refused by its size alone: hashing it
        // would take minutes to reach the same verdict.
        let actualSha256 = actualBytes == expectedBytes ? try sha256(of: url, progress: progress) : DigestReport.notComputed
        return DigestReport(path: path, expectedBytes: expectedBytes,
                            actualBytes: actualBytes, expectedSha256: expectedSha256,
                            actualSha256: actualSha256)
    }
}

extension Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
