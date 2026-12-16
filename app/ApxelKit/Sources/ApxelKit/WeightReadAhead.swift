import Darwin
import Foundation

/// Overlap the first GPU pass over the mapped GGUF with sequential reads into
/// the file cache. Each read uses the same scratch buffer. Nothing is pinned
/// and decoding never waits for the reader to finish.
public enum WeightReadAhead {
    public static func start(_ file: URL) -> Task<Void, Never>? {
        guard file.pathExtension.lowercased() == "gguf",
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              [.nominal, .fair].contains(ProcessInfo.processInfo.thermalState) else { return nil }
        return Task.detached(priority: .utility) {
            readMissingBlocks(file)
        }
    }

    // mincore only advises the reader. A cache miss, error or eviction can
    // never affect what the loader sees through its own mapping.
    @discardableResult
    static func readMissingBlocks(_ file: URL) -> Int {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return 0 }
        let size = Int(info.st_size)
        guard let base = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0),
              base != MAP_FAILED else { return 0 }
        defer { munmap(base, size) }
        let block = FileDigest.chunkBytes
        let page = Int(getpagesize())
        var flags = [CChar](repeating: 0, count: block / page)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: page)
        defer { buffer.deallocate() }
        var read = 0
        for offset in stride(from: 0, to: size, by: block) {
            if Task.isCancelled { break }
            let count = min(block, size - offset)
            guard mincore(base + offset, count, &flags) == 0 else { break }
            let pages = (count + page - 1) / page
            if flags.prefix(pages).allSatisfy({ $0 & 1 != 0 }) { continue }
            guard pread(fd, buffer, count, off_t(offset)) == count else { break }
            read += count
        }
        return read
    }
}
