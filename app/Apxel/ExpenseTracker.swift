import ApxelKit
import BackgroundTasks
import Photos
import UIKit
import os
import Vision

/// All synchronous PhotoKit and Vision requests run on this worker, away from the UI.
private actor ReceiptScanner {
    private var file: URL {
        URL.applicationSupportDirectory.appending(path: "Expenses/book.json")
    }

    func load() throws -> ExpenseBook {
        guard FileManager.default.fileExists(atPath: file.path) else { return ExpenseBook() }
        return try JSONDecoder().decode(ExpenseBook.self, from: Data(contentsOf: file))
    }

    func save(_ book: ExpenseBook) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(book).write(to: file, options: [.atomic, .completeFileProtection])
    }

    private let engine = makeEngine()
    private let omni = OmniSession()

    private func read(_ asset: PHAsset, allowReview: Bool, crop: inout Data?) throws -> [ReceiptLine]? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        var image: CGImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1440, height: 3000),
                                             contentMode: .aspectFit, options: options) { result, _ in
            image = result?.cgImage
        }
        guard let image else { return nil }
        let request = VisionOCR.receipt()
        let handler = VNImageRequestHandler(cgImage: image)
        func recognize() throws -> [(CGRect, VNRecognizedText)] {
            try VisionOCR.perform(request, on: handler)
            return (request.results ?? []).compactMap { observation -> (CGRect, VNRecognizedText)? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return (observation.boundingBox, candidate)
            }
        }
        var rows = try recognize()
        var lines = rows.map { ReceiptLine($1.string, confidence: $1.confidence) }
        let date = asset.creationDate ?? Date()
        var next = ReceiptReader.followUp(lines, date: date)
        let initialCount = lines.count
        // A failed OCR pass on the large payment heading is common in dark mode and beside a logo.
        // Read a magnified crop, preserving the original rows and all failure/refund markers.
        if next == .recoverText,
           lines.contains(where: { $0.text.range(of: #"[¥￥]|\d+[.]\d{2}|支付|付款|成功"#, options: .regularExpression) != nil }),
           let crop = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.height / 2)),
           let context = CGContext(data: nil, width: crop.width * 2, height: crop.height * 2,
                                   bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            if let enlarged = context.makeImage() {
                let heading = VNRecognizeTextRequest()
                heading.recognitionLevel = .accurate
                heading.recognitionLanguages = ["zh-Hans"]
                heading.usesLanguageCorrection = false
                _ = try? VisionOCR.perform(heading, on: VNImageRequestHandler(cgImage: enlarged))
                for result in heading.results ?? [] {
                    guard let candidate = result.topCandidates(1).first,
                          candidate.string.range(of: #"支付|付款|成功|交易|退款|失败"#, options: .regularExpression) != nil,
                          !lines.contains(where: { $0.text == candidate.string }) else { continue }
                    let box = result.boundingBox
                    let mapped = CGRect(x: box.minX, y: 0.5 + box.minY / 2, width: box.width, height: box.height / 2)
                    rows.insert((mapped, candidate), at: 0)
                    lines.insert(ReceiptLine(candidate.string, confidence: candidate.confidence), at: 0)
                }
            }
        }
        if lines.count != initialCount { next = ReceiptReader.followUp(lines, date: date) }
        if next == .recoverText, lines.isEmpty || lines.contains(where: {
            $0.text.range(of: #"支付|付款|交易|收款方|成功|[¥￥]"#, options: .regularExpression) != nil
        }) {
            // A second Chinese pass can recover a checkmark joined to the success label.
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.015
            let retry = try recognize()
            let retried = retry.map { ReceiptLine($1.string, confidence: $1.confidence) }
            let combined = lines + retried
            // Never retry away an explicit rejection such as a refund or failed transaction.
            if let recovered = ReceiptReader.read(retried, date: date),
               ReceiptReader.read(combined, date: date) != nil {
                lines = retried
                rows = retry
                next = recovered.pending ? .verifyDigits : .finish
            }
        }
        guard next == .verifyDigits,
              rows.contains(where: { $1.string.contains(".") }) else { return lines }

        // Recheck only probable receipts. Use a numeric pass without Chinese language correction.
        let numbers = VNRecognizeTextRequest()
        numbers.recognitionLevel = .accurate
        let inlineAmount = rows.contains { _, candidate in
            candidate.string.range(of: #"[\p{Han}].*\d+\.\d{2}"#, options: .regularExpression) != nil
        }
        numbers.recognitionLanguages = inlineAmount ? ["zh-Hans", "en-US"] : ["en-US"]
        numbers.usesLanguageCorrection = false
        try VisionOCR.perform(numbers, on: handler)
        let checked = rows.map { box, candidate in
            let verified = numbers.results?.contains { other in
                let overlap = box.intersection(other.boundingBox)
                guard overlap.height > box.height * 0.6, overlap.width > box.width * 0.45,
                      let number = other.topCandidates(1).first, number.confidence >= 0.3 else { return false }
                return ReceiptReader.sameAmount(candidate.string, number.string)
            } ?? false
            return ReceiptLine(candidate.string, confidence: candidate.confidence, verifiedDigits: verified)
        }
        if allowReview, ReceiptReader.read(checked, date: date)?.pending == true {
            let boxes = rows.filter { _, text in
                text.string.range(of: #"付款|支付|交易|实付|[¥￥]|[0-9]\.[0-9]{2}"#, options: .regularExpression) != nil
            }.map(\.0)
            let area = boxes.reduce(CGRect.null) { $0.union($1) }
            if !area.isNull {
                let w = CGFloat(image.width), h = CGFloat(image.height)
                let rect = CGRect(x: area.minX * w, y: (1 - area.maxY) * h, width: area.width * w, height: area.height * h)
                    .insetBy(dx: -w * 0.06, dy: -h * 0.03)
                if let region = image.cropping(to: rect.intersection(CGRect(x: 0, y: 0, width: w, height: h))) {
                    crop = try? OmniMedia.pixels(region)
                }
            }
        }
        return checked
    }

    private func review(_ pixels: Data, folder: URL) async throws -> String {
        try Task.checkCancellation()
        let log = OSSignposter(subsystem: "org.apxel.inference", category: "Assistant")
        let interval = log.beginInterval("Receipt visual review", id: log.makeSignpostID())
        defer { log.endInterval("Receipt visual review", interval) }
        let answer = try await omni.ask(on: engine, folder: folder,
            question: "这是付款截图。仅当付款成功且未退款时输出实际支付的人民币金额，保留两位小数，不要货币符号。待付款、失败、退款或无法确认时只输出 NONE。不要解释。",
            history: [], photo: pixels, sound: Data(), limit: 24, publish: { _ in })
        return answer.text
    }

    func scan(from since: Date, book: ExpenseBook, allowReview: Bool) async throws -> (ExpenseBook, Bool) {
        let store = ModelStore(root: ModelStore.defaultRoot())
        let canReview = allowReview && store.isPlaced(ModelManifest.lfm3Omni)
        var usedOmni = false
        defer { if usedOmni { omni.releaseModel(on: engine) } }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND (mediaSubtypes & %d) != 0",
                                        since as NSDate, PHAssetMediaSubtype.photoScreenshot.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        var updated = book
        updated.prepareForScan()
        var count = 0
        #if DEBUG
        var outcomes: [String] = []
        #endif
        // Commit between small batches. Unavailable iCloud assets stay eligible for a future scan.
        for i in 0..<assets.count {
            try Task.checkCancellation()
            let asset = assets.object(at: i)
            guard let date = asset.creationDate, date >= since, asset.mediaSubtypes.contains(.photoScreenshot),
                  !updated.hasProcessed(asset.localIdentifier, at: date) else { continue }
            let system = ProcessInfo.processInfo
            let reviewAllowed = canReview && !system.isLowPowerModeEnabled &&
                system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue &&
                os_proc_available_memory() > (usedOmni ? 640 << 20 : ModelManifest.lfm3Omni.totalBytes + (768 << 20))
            var crop: Data?
            guard let lines = try? autoreleasepool(invoking: { try read(asset, allowReview: reviewAllowed, crop: &crop) }) else { continue }
            var answer: String?
            if let crop,
               await MainActor.run(body: { UIApplication.shared.applicationState == .active }) {
                usedOmni = true
                answer = try? await review(crop, folder: store.home(ModelManifest.lfm3Omni))
            }
            try Task.checkCancellation()
            let result = updated.ingest(lines, asset: asset.localIdentifier, date: date, visualAnswer: answer)
            #if DEBUG
            outcomes.append(result.rawValue)
            #endif
            count += 1
            if count == 6 { break }
        }
        try Task.checkCancellation()
        if count > 0 {
            try save(updated)
            #if DEBUG
            // Only opt-in development runs expose anonymous result codes. No OCR text or ledger fields.
            if CommandLine.arguments.contains("expense-diagnostics") {
                let status = FileManager.default.temporaryDirectory.appendingPathComponent("expense-results-v4.txt")
                try? Data(outcomes.joined(separator: " ").utf8).write(to: status, options: [.atomic, .completeFileProtection])
            }
            #endif
        }
        return (updated, count == 6)
    }
}

private final class PhotoChanges: NSObject, PHPhotoLibraryChangeObserver {
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            guard UIApplication.shared.applicationState == .active else { return }
            await ExpenseTracker.shared.refresh()
        }
    }
}

@Observable @MainActor
final class ExpenseTracker {
    static let shared = ExpenseTracker()
    static let refreshID = "org.example.apxel.expenses"
    private let worker = ReceiptScanner()
    private let observer = PhotoChanges()
    private var observing = false
    private var rerun = false
    private var loaded = false
    private(set) var busy = false
    private(set) var error = false
    private(set) var book = ExpenseBook()
    private(set) var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var enabled = !UserDefaults.standard.bool(forKey: "expenses.paused")
    private var since: Date? {
        get { UserDefaults.standard.object(forKey: "expenses.since") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "expenses.since") }
    }
    var readable: Bool { access == .authorized || access == .limited }

    func setEnabled(_ value: Bool) {
        guard !busy else { return }
        enabled = value
        UserDefaults.standard.set(!value, forKey: "expenses.paused")
        if !value {
            since = nil
            stopObserving()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
        } else {
            Task { await refresh(ask: true) }
        }
    }

    private func stopObserving() {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        observing = false
    }

    func schedule() {
        guard enabled, readable, since != nil else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func refresh(ask: Bool = false, background: Bool = false) async {
        if background { schedule() }
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        guard !busy else { rerun = true; return }
        busy = true
        defer {
            busy = false
            if rerun {
                rerun = false
                Task { await refresh() }
            }
        }
        do {
            error = false
            if !loaded { book = try await worker.load(); loaded = true }
            guard enabled else { return }
            access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if ask, access == .notDetermined, UIApplication.shared.applicationState == .active {
                access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            guard readable else {
                stopObserving()
                if access == .denied || access == .restricted { since = nil }
                return
            }
            if since == nil && !background { since = Date() }
            guard let since else { return }
            if !observing && !background { PHPhotoLibrary.shared().register(observer); observing = true }
            if !background { schedule() }
            repeat {
                let (next, more) = try await worker.scan(from: since, book: book, allowReview: !background)
                book = next
                if !more || background || UIApplication.shared.applicationState != .active { break }
                await Task.yield()
            } while !Task.isCancelled
        } catch is CancellationError {
        } catch { self.error = true }
    }

    func change(_ entry: Expense, delete: Bool = false) async {
        guard loaded, !busy else { return }
        busy = true
        defer {
            busy = false
            if rerun { rerun = false; Task { await refresh() } }
        }
        var next = book
        if delete { next.remove(entry.id) } else { next.update(entry) }
        do {
            try await worker.save(next)
            book = next
            error = false
        } catch { self.error = true }
    }
}
