import Darwin
import Foundation
import Testing

@testable import ApxelKit

@Suite("Import and placement")
struct ImportTests {
    /// A manifest entry with small files, so the whole import path runs in a test.
    private static func smallEntry() -> ModelEntry {
        ModelEntry(id: "small", displayName: "small", purpose: .chat, files: [
            ModelFile(role: .weights, path: "weights.bin", bytes: 3,
                      sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 0,
                      sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 1,
                      sha256: "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881"),
        ])
    }

    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("A good import places the model and writes a receipt")
    func goodImport() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Self.writeSources(to: source)
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        let events = Locked<[ImportEvent]>([])
        let outcome = try await Deployment.importModel(
            entry, from: .files(entry.files.map { source.appendingPathComponent($0.path) }),
            store: store) { events.append($0) }

        #expect(outcome.state.isPlaced)
        #expect(store.isPlaced(entry))
        let weights = try #require(entry.file(.weights))
        #expect(try Data(contentsOf: store.fileURL(entry, weights)) == Data("abc".utf8))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
        let receipt = try #require(outcome.receipt)
        // Smallest first: the template is checked before 6.35 GiB would be moved.
        #expect(receipt.files.map(\.path) == ["tokenizer.json", "chat_template.jinja", "weights.bin"])
        #expect(receipt.files.allSatisfy { $0.seconds >= 0 })
        #expect(events.value.contains { if case .checked = $0 { return true } else { return false } })
    }

    @Test("A file that differs is refused, nothing is placed, and staging is removed")
    func wrongFileIsRefused() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Self.writeSources(to: source)
        try Data("abd".utf8).write(to: source.appendingPathComponent("weights.bin"))
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        let outcome = try await Deployment.importModel(
            entry, from: .files(entry.files.map { source.appendingPathComponent($0.path) }),
            store: store) { _ in }

        guard case .refused(let checks) = outcome.state else {
            Issue.record("a differing file must be refused, got \(outcome.state)")
            return
        }
        #expect(checks.count == 3)
        #expect(Deployment.reasons(checks: checks).count == 1)
        #expect(!store.isPlaced(entry))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    @Test("A wrong small file is refused before the weights are moved")
    func wrongSmallFileStopsEarly() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Self.writeSources(to: source)
        try Data("y".utf8).write(to: source.appendingPathComponent("chat_template.jinja"))
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        let moved = Locked<[String]>([])

        let outcome = try await Deployment.importModel(
            entry, from: .files(entry.files.map { source.appendingPathComponent($0.path) }),
            store: store) { event in
            if case .progress(let progress) = event, progress.phase == .copying, progress.path == "weights.bin" {
                moved.append(progress.path)
            }
        }

        guard case .refused(let checks) = outcome.state else {
            Issue.record("a differing template must be refused, got \(outcome.state)")
            return
        }
        // The 0-byte tokenizer is checked before the 1-byte template; the weights are never copied.
        #expect(checks.map(\.file.role) == [.tokenizer, .chatTemplate])
        #expect(checks.map(\.report.verdict) == [.matches, .differs])
        #expect(moved.value.isEmpty)
        #expect(!store.isPlaced(entry))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    @Test("A file that was not picked stops the import and leaves nothing in staging")
    func missingFile() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Self.writeSources(to: source)
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        await #expect(throws: ImportError.missingFile("chat_template.jinja")) {
            try await Deployment.importModel(
                entry, from: .files([source.appendingPathComponent("weights.bin"),
                                     source.appendingPathComponent("tokenizer.json")]),
                store: store) { _ in }
        }
        #expect(!store.isPlaced(entry))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    @Test("Without a receipt the model does not count as placed")
    func receiptIsRequired() throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        try FileManager.default.createDirectory(at: store.home(entry), withIntermediateDirectories: true)
        try Self.writeSources(to: store.home(entry))
        #expect(store.filesPresent(entry))
        #expect(!store.isPlaced(entry))
    }

    @Test("A model that keeps a file in a folder is imported from a folder")
    func nestedFolderImport() async throws {
        let entry = Self.nestedEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try Self.writeNestedSources(to: source)
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        let outcome = try await Deployment.importModel(entry, from: .folder(source), store: store) { _ in }
        #expect(outcome.state.isPlaced)
        #expect(store.isPlaced(entry))
        let codec = try #require(entry.file(.speechTokenizer))
        // The file lands in the folder its path names, not flattened beside the rest.
        #expect(try Data(contentsOf: store.fileURL(entry, codec)) == Data("codec".utf8))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
        // The receipt names the path, so two files named `model.safetensors` stay apart.
        #expect(outcome.receipt?.files.map(\.path).sorted() == ["codec/model.safetensors", "model.safetensors"])
    }

    @MainActor
    @Test("Selecting a whole model folder keeps the source and imports an independent verified copy")
    func pickedFolder() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = Self.nestedEntry()
        let source = root.appendingPathComponent("incoming")
        try Self.writeNestedSources(to: source)
        let store = ModelStore(root: root.appendingPathComponent("Models"))
        let model = ApxelModel(engine: UnavailableEngine(), store: store, entry: entry)
        await model.importPickedFolder(source)
        await Task.yield()
        #expect(model.isPlaced)
        #expect(model.progress == nil)
        let file = try #require(entry.file(.speechTokenizer))
        let original = source.appendingPathComponent(file.path)
        #expect(try Data(contentsOf: original) == Data("codec".utf8))
        try Data("other".utf8).write(to: original)
        #expect(try Data(contentsOf: store.fileURL(entry, file)) == Data("codec".utf8))
        await model.importPickedFolder(source)
        #expect(model.deployment.isRefused)
        #expect(try Data(contentsOf: store.fileURL(entry, file)) == Data("codec".utf8))
    }

    @Test("Read-ahead handles a partial last page, missing paths and empty files without changing the source")
    func readAhead() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("weights.gguf")
        #expect(WeightReadAhead.readMissingBlocks(file) == 0)
        try Data().write(to: file)
        #expect(WeightReadAhead.readMissingBlocks(file) == 0)
        let bytes = Data(repeating: 42, count: FileDigest.chunkBytes + 17)
        try bytes.write(to: file)
        let read = WeightReadAhead.readMissingBlocks(file)
        #expect([0, 17, FileDigest.chunkBytes, bytes.count].contains(read))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(WeightReadAhead.start(root.appendingPathComponent("tokenizer.json")) == nil)
    }

    @Test("Picked files cannot carry a model that keeps a file in a folder")
    func pickedFilesCannotCarryNestedPaths() async throws {
        let entry = Self.nestedEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        try Self.writeNestedSources(to: source)
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        let picked = [source.appendingPathComponent("model.safetensors"),
                      source.appendingPathComponent("codec/model.safetensors")]

        // The refusal names what to do instead of hashing whichever file the
        // picker happened to hand over first.
        await #expect(throws: ImportError.noFolderInPickedFiles("codec/model.safetensors")) {
            try await Deployment.importModel(entry, from: .files(picked), store: store) { _ in }
        }
        #expect(!store.isPlaced(entry))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    /// A folder on the local network is downloaded, checked and placed with its
    /// folder kept, so a loader that reads `speech_tokenizer/model.safetensors`
    /// finds it there.
    @Test("A download keeps the folder a file's path names")
    func nestedDownloadImport() async throws {
        let entry = Self.nestedEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let server = try TinyServer { path in
            guard let body = Self.nestedServed[path] else { return (404, Data("no such file".utf8)) }
            return (200, body)
        }
        defer { server.stop() }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        let outcome = try await Deployment.importModel(
            entry, from: .download(base: URL(string: "http://127.0.0.1:\(server.port)/")!),
            store: store) { _ in }

        #expect(outcome.state.isPlaced)
        let codec = try #require(entry.file(.speechTokenizer))
        #expect(try Data(contentsOf: store.fileURL(entry, codec)) == Data("codec".utf8))
    }

    /// Two files, one of them at a path that names a folder, named the same as
    /// the other's last component so a flattened import cannot be mistaken for
    /// a correct one.
    private static func nestedEntry() -> ModelEntry {
        ModelEntry(id: "nested", displayName: "nested", purpose: .speech, files: [
            ModelFile(role: .weights, path: "model.safetensors", bytes: 3,
                      sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ModelFile(role: .speechTokenizer, path: "codec/model.safetensors", bytes: 5,
                      sha256: "a40d3dbcfe8eb987bfc1b486ec494e2d6a1a7f0388feb88909017c2a8b94b4f4"),
        ])
    }

    private static func writeNestedSources(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("codec"),
                                                withIntermediateDirectories: true)
        for (path, data) in nestedServed {
            try data.write(to: directory.appendingPathComponent(String(path.dropFirst())))
        }
    }

    /// What the test server answers with, by request path. Both files are named
    /// `model.safetensors`, and the folder's is under `codec/`.
    private static let nestedServed = ["/model.safetensors": Data("abc".utf8),
                                       "/codec/model.safetensors": Data("codec".utf8)]

    @Test("A folder on the local network is downloaded, checked and placed")
    func downloadImport() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let server = try TinyServer { path in
            guard let body = Self.served[path] else { return (404, Data("no such file".utf8)) }
            return (200, body)
        }
        defer { server.stop() }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        let outcome = try await Deployment.importModel(
            entry, from: .download(base: URL(string: "http://127.0.0.1:\(server.port)/")!),
            store: store) { _ in }

        #expect(outcome.state.isPlaced)
        let weights = try #require(entry.file(.weights))
        let template = try #require(entry.file(.chatTemplate))
        #expect(try Data(contentsOf: store.fileURL(entry, weights)) == Data("abc".utf8))
        #expect(try Data(contentsOf: store.fileURL(entry, template)) == Data("x".utf8))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    @Test("A file the server does not have stops the import and places nothing")
    func downloadRefused() async throws {
        let entry = Self.smallEntry()
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The 0-byte tokenizer is fetched first and is fine; the template is not there.
        let server = try TinyServer { path in
            path == "/tokenizer.json" ? (200, Data()) : (404, Data("<html>not found</html>".utf8))
        }
        defer { server.stop() }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))

        await #expect(throws: ImportError.httpStatus(404)) {
            try await Deployment.importModel(
                entry, from: .download(base: URL(string: "http://127.0.0.1:\(server.port)/")!),
                store: store) { _ in }
        }
        #expect(!store.isPlaced(entry))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    /// What the test server answers with, by request path.
    private static let served = ["/weights.bin": Data("abc".utf8), "/tokenizer.json": Data(),
                                 "/chat_template.jinja": Data("x".utf8)]

    /// The three source files the small entry expects, each with the bytes it must have.
    private static func writeSources(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: directory.appendingPathComponent("weights.bin"))
        try Data().write(to: directory.appendingPathComponent("tokenizer.json"))
        try Data("x".utf8).write(to: directory.appendingPathComponent("chat_template.jinja"))
    }
}

/// A box so a callback that runs off the test's thread can append to a list.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func append<Element>(_ element: Element) where Value == [Element] {
        lock.lock(); defer { lock.unlock() }
        storage.append(element)
    }
}

/// A one-thread HTTP server on 127.0.0.1, so the download path runs against a
/// real socket instead of a stand-in. It answers each request from `handler`,
/// sends `Connection: close`, and never reads more than the request line.
private final class TinyServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16

    init(handler: @escaping @Sendable (String) -> (Int, Data)) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        var actual = sockaddr_in()
        var length = size
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listenFD = fd
        port = UInt16(bigEndian: actual.sin_port)
        Thread { Self.serve(fd, handler) }.start()
    }

    /// Makes the blocked `accept` return, which ends the thread.
    func stop() {
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    private static func serve(_ fd: Int32, _ handler: @Sendable (String) -> (Int, Data)) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            defer { close(client) }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = read(client, &buffer, buffer.count)
            let request = String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
            guard let first = request.split(separator: "\r\n").first else { continue }
            let parts = first.split(separator: " ")
            guard parts.count >= 2 else { continue }
            let (status, body) = handler(String(parts[1]))
            let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Not Found")\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var out = Data(head.utf8)
            out.append(body)
            out.withUnsafeBytes { raw in
                var sent = 0
                while sent < raw.count {
                    let written = write(client, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                    if written <= 0 { break }
                    sent += written
                }
            }
        }
    }
}
