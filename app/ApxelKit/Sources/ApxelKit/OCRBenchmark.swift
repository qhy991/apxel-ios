import CoreText
import Vision
import os

/// Repeatable first-pass OCR workload. Never opens Photos, an expense book or a model store.
public actor OCRBenchmark {
    public init() {}

    public struct Report: Codable, Sendable {
        public let policy: String
        public let routes: [String: Int]
        public let samples: Int
        public let correct: Int
        public let elapsedSeconds: Double
        public let medianMS: Double
        public let p95MS: Double
        public let thermalStart: Int
        public let thermalEnd: Int
        public let lowPower: Bool
    }

    private struct Sample {
        let image: CGImage
        let heading: String
        let cents: Int?
    }

    private func sample(_ heading: String, amount: String, cents: Int?, dark: Bool) throws -> Sample {
        guard let context = CGContext(data: nil, width: 1170, height: 2532, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        context.setFillColor(gray: dark ? 0.08 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1170, height: 2532))
        for (index, text) in [heading, "示例咖啡店", "¥" + amount, "完成"].enumerated() {
            let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, index == 2 ? 105 : 58, nil)
            let attributes = [kCTFontAttributeName: font,
                              kCTForegroundColorAttributeName: CGColor(gray: dark ? 1 : 0, alpha: 1)] as CFDictionary
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes))
            context.textPosition = CGPoint(x: 585 - CTLineGetTypographicBounds(line, nil, nil, nil) / 2,
                                           y: Double(2150 - 270 * index))
            CTLineDraw(line, context)
        }
        guard let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
        return Sample(image: image, heading: heading, cents: cents)
    }

    public func run(_ policy: VisionOCR.Policy, sustained: Bool = false) throws -> Report {
        let samples = try [
            sample("支付成功", amount: "26.50", cents: 2650, dark: false),
            sample("付款成功", amount: "128.00", cents: 12800, dark: true),
            sample("退款成功", amount: "66.60", cents: nil, dark: false),
            sample("付款失败", amount: "17.50", cents: nil, dark: true)
        ]
        func recognize(_ sample: Sample) throws -> (VisionOCR.Route, Bool) {
            try autoreleasepool {
                let request = VisionOCR.receipt()
                let route = try VisionOCR.perform(request, on: VNImageRequestHandler(cgImage: sample.image), policy: policy)
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first }
                    .map { ReceiptLine($0.string, confidence: $0.confidence) }
                let found = lines.contains { $0.text.replacingOccurrences(of: " ", with: "").contains(sample.heading) }
                return (route, found && ReceiptReader.read(lines, date: Date())?.cents == sample.cents)
            }
        }
        for sample in samples { _ = try recognize(sample) }
        let process = ProcessInfo.processInfo
        let thermal = process.thermalState.rawValue
        let lowPower = process.isLowPowerModeEnabled
        var durations = [Double]()
        var routes = [String: Int]()
        var correct = 0
        let log = OSSignposter(subsystem: "org.apxel.inference", category: "VisionOCR")
        let state = log.beginInterval("OCR benchmark", id: log.makeSignpostID(), "\(policy.rawValue, privacy: .public)")
        defer { log.endInterval("OCR benchmark", state) }
        let began = process.systemUptime
        for _ in 0..<(sustained ? 150 : 15) {
            for sample in samples {
                try Task.checkCancellation()
                let start = process.systemUptime
                let (route, match) = try recognize(sample)
                durations.append((process.systemUptime - start) * 1000)
                routes[route.rawValue, default: 0] += 1
                if match { correct += 1 }
            }
        }
        let elapsed = process.systemUptime - began
        durations.sort()
        let count = durations.count
        return Report(policy: policy.rawValue, routes: routes, samples: count, correct: correct,
                      elapsedSeconds: elapsed, medianMS: (durations[count / 2 - 1] + durations[count / 2]) / 2,
                      p95MS: durations[(95 * count + 99) / 100 - 1],
                      thermalStart: thermal, thermalEnd: process.thermalState.rawValue, lowPower: lowPower)
    }
}
