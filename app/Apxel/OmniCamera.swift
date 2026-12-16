import ApxelKit
@preconcurrency import AVFoundation
import CoreImage
import SwiftUI

/// Session configuration, capture and teardown all run on the same queue.
/// Limit the preview to five frames/s and keep only the newest image.
private final class CameraFrames: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "OmniCamera")
    private let capture = AVCaptureSession()
    private let context = CIContext()
    private var last = -Double.infinity
    private let channel = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var frames: AsyncStream<Data> { channel.stream }

    func start() {
        queue.async { [self] in
            let output = AVCaptureVideoDataOutput()
            capture.sessionPreset = .vga640x480
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  capture.canAddInput(input) else { channel.continuation.finish(); return }
            capture.addInput(input)
            guard capture.canAddOutput(output) else { channel.continuation.finish(); return }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            capture.addOutput(output)
            capture.startRunning()
            if !capture.isRunning { channel.continuation.finish() }
        }
    }

    func stop() {
        queue.async { [self] in
            capture.stopRunning()
            channel.continuation.finish()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= 0.2, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        last = now
        // The app is portrait-only and uses the rear camera.
        let image = CIImage(cvPixelBuffer: buffer).oriented(.right)
        if let data = context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB()) {
            channel.continuation.yield(data)
        }
    }
}

struct OmniCamera: View {
    let model: ApxelModel
    let session: OmniSession
    let media: OmniMedia
    let attach: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var frame: Data?
    @State private var description = ""
    @State private var problem: String?
    @State private var live = false
    @State private var processing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Color.black
                    if let frame, let image = UIImage(data: frame) {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else if problem == nil { ProgressView().tint(.white) }
                }.clipShape(.rect(cornerRadius: 22))
                if let problem { Text(problem).foregroundStyle(.red) }
                if !description.isEmpty { Text(description).font(.body).lineLimit(5) }
                if processing { ProgressView().controlSize(.small) }
                Text("Live descriptions sample one frame at a time on this device. No video is saved.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button {
                        live.toggle()
                    } label: {
                        if live { Label("Pause", systemImage: "pause.fill") }
                        else { Label("Describe live", systemImage: "eye") }
                    }.buttonStyle(.bordered)
                    Button {
                        guard let frame else { return }
                        live = false
                        dismiss()
                        attach(frame)
                    } label: { Label("Use frame", systemImage: "camera") }.buttonStyle(.borderedProminent)
                }.disabled(frame == nil)
            }.padding()
            .navigationTitle("Camera").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await preview() }
            .task(id: live) { if live { await describe() } }
            .onChange(of: phase) { _, new in
                if new == .background { live = false; dismiss() }
            }
        }
    }

    private func preview() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            problem = word("Allow camera access in Settings to use live descriptions.")
            return
        }
        guard !Task.isCancelled else { return }
        let camera = CameraFrames()
        camera.start()
        defer { camera.stop() }
        for await data in camera.frames {
            if Task.isCancelled { return }
            frame = data
        }
        if !Task.isCancelled { problem = word("Camera unavailable.") }
    }

    private func describe() async {
        problem = nil
        var previous: Data?
        while !Task.isCancelled, live, let current = frame {
            if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                problem = word("Live descriptions paused while this iPhone cools down.")
                live = false
                return
            }
            do {
                if previous != current {
                    previous = current
                    processing = true
                    defer { processing = false }
                    let pixels = try await media.downsample(current, side: 256)
                    let reply = try await session.ask(on: model.engine, folder: model.store.home(model.entry),
                        question: word("Describe the photo in one sentence."), history: [],
                        photo: pixels, sound: Data(), limit: 48) { _ in }
                    try Task.checkCancellation()
                    description = reply.text
                }
                try await Task.sleep(for: .seconds(2))
            } catch is CancellationError { return }
            catch { problem = Failure(error).message; live = false; return }
        }
    }
}
