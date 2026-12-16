import Darwin
import Foundation

/// Where the app keeps a deployed model: one folder per model id under
/// Documents/Models, and a staging folder where a file is verified before it is
/// moved into place.
public struct ModelStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// The app's own folder: Documents/Models.
    public static func defaultRoot() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models")
    }

    public func home(_ entry: ModelEntry) -> URL { root.appendingPathComponent(entry.id) }

    /// Where a manifest file sits once it is placed. A path that names a folder
    /// is placed in that folder, which `promote` makes.
    public func fileURL(_ entry: ModelEntry, _ file: ModelFile) -> URL {
        home(entry).appendingPathComponent(file.path)
    }

    /// Where a manifest file sits while it is being verified, under the same
    /// relative path so the digest is taken of the file in the shape it will
    /// have once it is placed.
    public func stagedURL(_ entry: ModelEntry, _ file: ModelFile) -> URL {
        staging(entry).appendingPathComponent(file.path)
    }
    public func staging(_ entry: ModelEntry) -> URL { root.appendingPathComponent("staging-\(entry.id)") }
    public func receiptURL(_ entry: ModelEntry) -> URL { home(entry).appendingPathComponent("receipt.json") }

    /// A folder beside `Models`, in the app's Documents, that files were put
    /// into from outside. The app imports from it by name.
    public func incoming(_ name: String) -> URL {
        root.deletingLastPathComponent().appendingPathComponent(name)
    }

    public func filesPresent(_ entry: ModelEntry) -> Bool {
        entry.files.allSatisfy { file in
            FileManager.default.fileExists(atPath: fileURL(entry, file).path)
        }
    }

    public func receipt(_ entry: ModelEntry) -> PlacementReceipt? {
        guard let data = try? Data(contentsOf: receiptURL(entry)) else { return nil }
        return try? JSONDecoder().decode(PlacementReceipt.self, from: data)
    }

    /// The model counts as placed only with a receipt that names it and every
    /// file on disk. The app does not hash 6.35 GiB again on every launch: the
    /// receipt is what the last verification found.
    public func isPlaced(_ entry: ModelEntry) -> Bool {
        guard let receipt = receipt(entry) else { return false }
        if entry.id == ModelManifest.clef.id,
           !FileManager.default.fileExists(atPath: home(entry).appendingPathComponent("preprocessor_config.json").path) {
            return false
        }
        return receipt.modelId == entry.id && filesPresent(entry)
    }

    /// Moves verified files from staging into the model's folder and writes the receipt.
    public func promote(_ entry: ModelEntry, receipt: PlacementReceipt) throws {
        let fm = FileManager.default
        let staged = staging(entry)
        if entry.id == ModelManifest.clef.id {
            // The MLX export bundles the image settings in processor_config.
            // The pinned loader expects the same object in its own file.
            let data = try Data(contentsOf: staged.appendingPathComponent("processor_config.json"))
            let processor = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let image = processor?["image_processor"] as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try JSONSerialization.data(withJSONObject: image, options: .sortedKeys)
                .write(to: staged.appendingPathComponent("preprocessor_config.json"), options: .atomic)
        }
        try JSONEncoder().encode(receipt).write(to: staged.appendingPathComponent("receipt.json"), options: .atomic)
        if fm.fileExists(atPath: home(entry).path) {
            _ = try fm.replaceItemAt(home(entry), withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: home(entry))
        }
    }

    public func partialBytes(_ entry: ModelEntry) -> Int64 {
        entry.files.reduce(0) { sum, file in
            sum + min(file.bytes, FileDigest.size(of: stagedURL(entry, file)) ?? 0)
        }
    }

    public func removeStaging(_ entry: ModelEntry) {
        try? FileManager.default.removeItem(at: staging(entry))
    }

    public func removeIncoming(_ name: String) {
        try? FileManager.default.removeItem(at: incoming(name))
    }
}

/// What the last verification found, kept next to the model.
public struct PlacementReceipt: Codable, Sendable, Hashable {
    public let modelId: String
    /// ISO 8601, UTC.
    public let verifiedAt: String
    public let files: [FileVerification]

    public init(modelId: String, verifiedAt: String, files: [FileVerification]) {
        self.modelId = modelId
        self.verifiedAt = verifiedAt
        self.files = files
    }
}

/// Where an import gets its bytes. Both paths work without a Mac.
public enum ImportSource: Sendable {
    /// Files the person picked, in the Files app or any other document provider.
    /// Every manifest name must be among them, whatever the files are called
    /// elsewhere. A picked file carries no folder, so this source can only
    /// import a model whose paths are names.
    case files([URL])
    /// A folder that holds the model's files at the paths the manifest gives,
    /// such as a folder in the app's Documents.
    case folder(URL)
    /// An HTTP folder that serves every file at its manifest path, on the
    /// local network.
    case download(base: URL)
    case hosted(cellular: Bool, provider: DownloadProvider = .modelScope)

    var resumable: Bool {
        if case .hosted = self { return true }
        return false
    }
}

/// What an import is doing, for the screen to show.
public enum ImportEvent: Sendable {
    case progress(ImportProgress)
    case checked(FileCheck)
}

public enum ImportError: Error, Sendable, Equatable {
    case missingFile(String)
    /// A picked file has no folder, so a model that keeps a file in a folder
    /// cannot be imported by picking files one at a time.
    case noFolderInPickedFiles(String)
    case httpStatus(Int)

    public var message: String {
        switch self {
        case .missingFile(let name): return "no file named \(name) was picked"
        case .noFolderInPickedFiles(let path):
            return "\(path) sits in a folder, and a picked file carries none. Import this model from a folder."
        case .httpStatus(let code): return "the server answered HTTP \(code)"
        }
    }
}

public struct ImportOutcome: Sendable {
    public let state: DeploymentState
    public let receipt: PlacementReceipt?

    public init(state: DeploymentState, receipt: PlacementReceipt?) {
        self.state = state
        self.receipt = receipt
    }
}

public extension Deployment {
    /// Copies or downloads each file into staging, checks it against the
    /// manifest, and either moves them into place with a receipt or refuses
    /// them and removes the staging folder.
    ///
    /// Smallest file first, and it stops at the first file that differs: a
    /// wrong 6 kB template is refused before 6.35 GiB of weights are moved.
    /// One wrong file refuses the whole deployment; the refusal carries what
    /// differs.
    static func importModel(_ entry: ModelEntry, from source: ImportSource, store: ModelStore,
                            report: @escaping @Sendable (ImportEvent) -> Void) async throws -> ImportOutcome {
        let staging = store.staging(entry)
        if !source.resumable { store.removeStaging(entry) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        if source.resumable {
            var directory = staging
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            let space = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let free = space?.volumeAvailableCapacityForImportantUsage,
               free < entry.totalBytes - store.partialBytes(entry) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        var checks: [FileCheck] = []
        var verifications: [FileVerification] = []
        do {
            for file in entry.files.sorted(by: { $0.bytes < $1.bytes }) {
                let staged = store.stagedURL(entry, file)
                try Task.checkCancellation()
                try await stage(file, entry: entry, from: source, to: staged, report: report)
                report(.progress(ImportProgress(phase: .verifying, path: file.path, bytesDone: 0, total: file.bytes)))
                let started = Date()
                var lastReported: Int64 = -1
                let digest = try FileDigest.report(for: staged, path: file.path,
                                                   expectedBytes: file.bytes, expectedSha256: file.sha256) { done in
                    // Once per 64 MiB and at the end; 6.35 GiB is 1,625 chunks.
                    guard lastReported < 0 || done - lastReported >= 64 << 20 || done == file.bytes else { return }
                    lastReported = done
                    report(.progress(ImportProgress(phase: .verifying, path: file.path, bytesDone: done, total: file.bytes)))
                }
                let check = FileCheck(file: file, report: digest)
                checks.append(check)
                verifications.append(FileVerification(path: file.path, bytes: digest.actualBytes,
                                                      sha256: digest.actualSha256,
                                                      seconds: Date().timeIntervalSince(started)))
                report(.checked(check))
                guard digest.verdict == .matches else {
                    store.removeStaging(entry)
                    return ImportOutcome(state: .refused(checks), receipt: nil)
                }
            }
        } catch {
            // A copy or a download that broke partway leaves bytes behind; they are not a placement.
            if !source.resumable { store.removeStaging(entry) }
            throw error
        }
        try Task.checkCancellation()
        let receipt = PlacementReceipt(
            modelId: entry.id,
            verifiedAt: ISO8601DateFormatter().string(from: Date()),
            files: verifications)
        try store.promote(entry, receipt: receipt)
        return ImportOutcome(state: .placed, receipt: receipt)
    }

    /// Copies or downloads one file into `destination`, which sits at the path
    /// the file keeps once it is placed. A path that names a folder gets that
    /// folder made here.
    private static func stage(_ file: ModelFile, entry: ModelEntry, from source: ImportSource, to destination: URL,
                              report: @escaping @Sendable (ImportEvent) -> Void) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let progress: @Sendable (Int64) -> Void = { done in
            report(.progress(ImportProgress(phase: .copying, path: file.path, bytesDone: done, total: file.bytes)))
        }
        progress(0)
        switch source {
        case .files(let urls):
            guard !file.path.contains("/") else { throw ImportError.noFolderInPickedFiles(file.path) }
            guard let url = urls.first(where: { $0.lastPathComponent == file.path }) else {
                throw ImportError.missingFile(file.path)
            }
            try Importer.copy(from: url, to: destination, progress: progress)
        case .folder(let folder):
            let url = under(folder, file.path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ImportError.missingFile(file.path)
            }
            try Importer.copy(from: url, to: destination, progress: progress)
        case .hosted(let cellular, let provider):
            guard let repository = entry.repository(for: file.role, provider: provider) else { throw URLError(.badURL) }
            let transfer = HostedDownload(destination: destination, expected: file.bytes, report: progress)
            try await transfer.fetch(repository.url(for: file), cellular: cellular)
        case .download(let base):
            try await Importer.download(under(base, file.path), to: destination) { done, _ in
                progress(done)
            }
        }
    }

    /// `url` with `path` as its path, one component at a time, so that a
    /// download address names the same nesting the folder has.
    private static func under(_ url: URL, _ path: String) -> URL {
        path.split(separator: "/").reduce(url) { $0.appendingPathComponent(String($1)) }
    }
}

/// Moves bytes into staging. Progress is reported in bytes so the screen can
/// show it; neither path holds a whole file in memory.
public enum Importer {
    public static func copy(from source: URL, to destination: URL,
                            progress: @escaping @Sendable (Int64) -> Void) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try? FileManager.default.removeItem(at: destination)
        // APFS can stage a local file by sharing its blocks. The destination
        // remains independent and still passes through the full digest check.
        if (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
           clonefile(source.path, destination.path, 0) == 0 {
            progress(FileDigest.size(of: destination) ?? 0)
            return
        }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? input.close()
            try? output.close()
        }
        var done: Int64 = 0
        var more = true
        while more {
            try autoreleasepool {
                guard let chunk = try input.read(upToCount: FileDigest.chunkBytes), !chunk.isEmpty else {
                    more = false
                    return
                }
                try output.write(contentsOf: chunk)
                done += Int64(chunk.count)
                progress(done)
            }
        }
    }

    /// Downloads `url` to `destination`. A response that is not 200 is an
    /// error: a server's error page must never be hashed as a model.
    public static func download(_ url: URL, to destination: URL,
                                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let downloader = Downloader(progress: progress)
        try await downloader.start(url, destination: destination)
    }
}

/// One download with progress. The delegate callbacks arrive on the session's
/// own serial queue, so the state here is touched by one thread at a time.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var destination: URL?
    private var failure: Error?

    init(progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.progress = progress
    }

    func start(_ url: URL, destination: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            self.destination = destination
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let destination else { return }
        do {
            if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
                throw ImportError.httpStatus(response.statusCode)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let continuation = self.continuation
        self.continuation = nil
        if let error = error ?? failure {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }
}
