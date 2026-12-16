import CoreML
import Vision
import os

/// No assignment by default. A device returned for one request is not
/// necessarily valid for a different revision, language, or recognition level.
public enum VisionOCR {
    public enum Policy: String, Sendable {
        case system, ane
        public static let current: Self = CommandLine.arguments.contains("--ocr-prefer-ane") ? .ane : .system
    }

    public enum Route: String, Sendable {
        case system, requestedANE, unsupported, fallback
    }

    private static let signposter = OSSignposter(subsystem: "org.apxel.inference", category: "VisionOCR")

    public static func receipt() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        request.customWords = ["支付成功", "实付金额", "付款成功", "交易单号", "收款方"]
        return request
    }

    @discardableResult
    public static func perform(_ request: VNRecognizeTextRequest, on handler: VNImageRequestHandler,
                               policy: Policy = .current) throws -> Route {
        let id = signposter.makeSignpostID()
        let interval = signposter.beginInterval("Text recognition", id: id, "\(policy.rawValue, privacy: .public)")
        defer { signposter.endInterval("Text recognition", interval) }
        let device: MLComputeDevice?
        if policy == .ane, let devices = try? request.supportedComputeStageDevices[.main] {
            device = devices.first { if case .neuralEngine = $0 { return true }; return false }
        } else {
            device = nil
        }
        let result = try route(policy, available: device != nil) { assigned in
            if assigned { request.setComputeDevice(device, for: .main) }
            defer { if assigned { request.setComputeDevice(nil, for: .main) } }
            try handler.perform([request])
        }
        signposter.emitEvent("Vision route", id: id, "\(result.rawValue, privacy: .public)")
        return result
    }

    static func route(_ policy: Policy, available: Bool, run: (Bool) throws -> Void) throws -> Route {
        try Task.checkCancellation()
        guard policy == .ane, available else {
            try run(false)
            return policy == .system ? .system : .unsupported
        }
        do {
            try run(true)
            return .requestedANE
        } catch let error as NSError where error.domain == VNErrorDomain &&
            [VNErrorCode.unsupportedComputeDevice.rawValue, VNErrorCode.unsupportedComputeStage.rawValue].contains(error.code) {
            try Task.checkCancellation()
            try run(false)
            return .fallback
        }
    }
}
