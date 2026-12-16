import Darwin
import Foundation

/// A text file that is appended to one line at a time, with no buffering of its
/// own: every line is a `write` to the kernel, so a process that is killed
/// partway leaves the lines it wrote before that on disk.
///
/// The file is opened for append, so a second writer, such as the engine
/// appending its own report lines, adds to the end instead of overwriting what
/// this wrote.
final class LineFile: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private var closed = false

    init?(url: URL) {
        descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
        guard descriptor >= 0 else { return nil }
    }

    func append(_ line: String) {
        var bytes = Array(line.utf8)
        bytes.append(0x0a)
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    // The file is the record. A line that cannot be written is lost;
                    // stopping the process that is being measured would lose more.
                    break
                }
            }
        }
    }

    /// Flushes and closes. The second call does nothing, so a file that is
    /// dropped after it was finished does not close the descriptor again.
    func finish() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        fsync(descriptor)
        close(descriptor)
    }
}
