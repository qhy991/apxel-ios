import Foundation

/// All writes and completion run on the session's serial delegate queue.
/// Cancellation invalidates the session, then waits for the writer to close.
final class HostedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let expected: Int64
    private let report: @Sendable (Int64) -> Void
    private var offset: Int64
    private var lastUpdate = Date.distantPast
    private var writer: FileHandle?
    private var failure: Error?
    private var completion: CheckedContinuation<Void, Error>?

    init(destination: URL, expected: Int64, report: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.expected = expected
        self.report = report
        offset = FileDigest.size(of: destination) ?? 0
    }

    func fetch(_ url: URL, cellular: Bool) async throws {
        try Task.checkCancellation()
        if offset > expected {
            try FileManager.default.removeItem(at: destination)
            offset = 0
        }
        report(offset)
        if offset == expected { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = cellular
        config.urlCache = nil
        // Even a cancellation before resume must wait for the continuation.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.isSuspended = true
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                task.resume()
                queue.isSuspended = false
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// ModelScope can serve a valid suffix with HTTP 200 for non-LFS files.
    /// A plain 200 is a full response. Validate ranges before touching the partial file.
    static func writeOffset(for http: HTTPURLResponse, requested: Int64, expected: Int64) throws -> Int64 {
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw ImportError.httpStatus(http.statusCode)
        }
        let range = http.value(forHTTPHeaderField: "Content-Range")
        if http.statusCode == 200 && range == nil { return 0 }
        guard range == "bytes \(requested)-\(expected - 1)/\(expected)" else {
            throw URLError(.badServerResponse)
        }
        return requested
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else {
                throw URLError(.badServerResponse)
            }
            offset = try Self.writeOffset(for: http, requested: offset, expected: expected)
            guard response.expectedContentLength < 0 || response.expectedContentLength == expected - offset else {
                throw URLError(.badServerResponse)
            }
            if offset == 0 { try Data().write(to: destination, options: .atomic) }
            let handle = try FileHandle(forWritingTo: destination)
            writer = handle
            try handle.seek(toOffset: UInt64(offset))
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard let writer, data.count <= expected - offset else { throw URLError(.badServerResponse) }
            try writer.write(contentsOf: data)
            offset += Int64(data.count)
            let now = Date()
            if now.timeIntervalSince(lastUpdate) >= 0.2 || offset == expected {
                lastUpdate = now
                report(offset)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try writer?.close()
            if let error = failure ?? error { throw error }
            guard offset == expected else { throw URLError(.networkConnectionLost) }
            completion?.resume()
        } catch {
            completion?.resume(throwing: error)
        }
        completion = nil
    }
}
