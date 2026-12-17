import ApxelKit
@preconcurrency import AVFoundation
import CoreImage
import SwiftUI

/// Session configuration, capture and teardown all run on the same queue.
/// Limit the preview to five frames/s and keep only the newest image.
final class CameraFrames: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "OmniCamera")
    private let capture = AVCaptureSession()
    private let context = CIContext()
    private var last = -Double.infinity
    private let channel = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var frames: AsyncStream<Data> { channel.stream }

    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observation: NSKeyValueObservation?
    private var connection: AVCaptureConnection?

    private func rotate(_ angle: CGFloat) {
        guard let connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    func start(front: Bool = false) {
        queue.async { [self] in
            capture.automaticallyConfiguresApplicationAudioSession = false
            let output = AVCaptureVideoDataOutput()
            capture.sessionPreset = .vga640x480
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  capture.canAddInput(input) else { channel.continuation.finish(); return }
            capture.addInput(input)
            guard capture.canAddOutput(output) else { channel.continuation.finish(); return }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            capture.addOutput(output)
            guard let link = output.connection(with: .video) else { channel.continuation.finish(); return }
            connection = link
            if link.isVideoMirroringSupported {
                link.automaticallyAdjustsVideoMirroring = false
                link.isVideoMirrored = false
            }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            rotation = coordinator
            rotate(coordinator.videoRotationAngleForHorizonLevelCapture)
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, update in
                guard let angle = update.newValue else { return }
                self?.queue.async { [weak self] in self?.rotate(angle) }
            }
            capture.startRunning()
            if !capture.isRunning { channel.continuation.finish() }
        }
    }

    func stop() {
        queue.async { [self] in
            observation?.invalidate()
            observation = nil
            rotation = nil
            connection = nil
            capture.stopRunning()
            channel.continuation.finish()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= 0.2, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        last = now
        // Feed upright, unmirrored pixels to the model. Mirror only the selfie preview.
        let image = CIImage(cvPixelBuffer: buffer)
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
    @State private var compare = false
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
                Toggle("Compare successive frames", isOn: $compare).disabled(live)
                Text("Similar frames are skipped. No video is saved.")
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
        var pacing = AutomaticPacing()
        while !Task.isCancelled, live, let current = frame {
            let system = ProcessInfo.processInfo
            guard let delay = pacing.delay(thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled) else {
                problem = word("Live descriptions paused while this iPhone cools down.")
                live = false
                return
            }
            do {
                let pixels = try await media.downsample(current, side: 256)
                if previous.map({ LiveInput.changed(pixels, since: $0) }) ?? true {
                    processing = true
                    defer { processing = false }
                    let pair = compare ? previous : nil
                    let prompt = pair == nil ? word("Describe the photo in one sentence.")
                        : word("What changed from the first image to the second? Answer in one sentence.")
                    let reply = try await session.ask(on: model.engine, folder: model.store.home(model.entry),
                        question: prompt, history: [], photo: (pair ?? Data()) + pixels,
                        sound: Data(), limit: 48) { _ in }
                    try Task.checkCancellation()
                    previous = pixels
                    description = reply.text
                }
                try await Task.sleep(for: .seconds(max(2, delay * 3)))
            } catch is CancellationError { return }
            catch { problem = Failure(error).message; live = false; return }
        }
    }
}
