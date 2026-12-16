import ApxelKit
import PhotosUI
import SwiftUI

struct OmniView: View {
    let model: ApxelModel
    @Environment(\.dismiss) private var dismiss
    @State private var session = OmniSession()
    @State private var media = OmniMedia()
    @State private var recorder = Recorder()
    @State private var reader = OmniReader()
    @State private var history: [[String]] = []
    @State private var lastQuestion = ""
    @State private var selection: PhotosPickerItem?
    @State private var importing = false
    @State private var preparing = false
    @State private var preview: UIImage?
    @State private var photo = Data()
    @State private var audio = Data()
    @State private var question = ""
    @State private var answer = ""
    @State private var result: OmniAnswer?
    @State private var problem: String?
    @State private var job: Task<Void, Never>?
    @State private var requestID = UUID()
    @FocusState private var typing: Bool

    private var running: Bool { job != nil }
    private var busy: Bool { running || preparing || recorder.busy }
    private var prompt: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(spacing: 12) {
                            Image("ApxelMark").resizable().frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Ask Omni").font(.title2.bold())
                                Text("Text, photos and sound on this iPhone").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        VStack(alignment: .leading, spacing: 14) {
                            attachments
                            if !history.isEmpty {
                                HStack {
                                    Label("Following up", systemImage: "arrowshape.turn.up.left")
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Button("Start fresh") { resetConversation() }.disabled(busy)
                                }
                                DisclosureGroup("Included messages") {
                                    ForEach(history.indices, id: \.self) { index in
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(history[index][0]).bold()
                                            Text(history[index][1]).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                                    }
                                }.font(.footnote)
                            }
                            TextField("Ask a question or describe a task", text: $question, axis: .vertical)
                                .lineLimit(3...7).focused($typing).disabled(busy)
                            Divider()
                            controls
                        }
                        .padding().background(.background, in: RoundedRectangle(cornerRadius: 22))
                        Text("Tap Follow up to include up to two previous exchanges. Changing attachments starts fresh. Audio limit is 30 seconds.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if !busy && history.isEmpty && answer.isEmpty && prompt.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Try a question").font(.headline)
                                if photo.isEmpty && audio.isEmpty {
                                    Button {
                                        Task {
                                            guard let data = UIImage(named: "ApxelMark")?.pngData() else { return }
                                            preparing = true
                                            defer { preparing = false }
                                            do {
                                                try await attachPhoto(data)
                                                question = word("What letter and colors do you see in this logo?")
                                            } catch { problem = Failure(error).message }
                                        }
                                    } label: { Label("Explore the Apxel logo", systemImage: "photo") }
                                    suggestion("Suggest three ideas for a weekend outdoors.", icon: "mountain.2")
                                } else {
                                    if !photo.isEmpty && !audio.isEmpty {
                                        suggestion("How does the recording relate to the photo?", icon: "link")
                                    }
                                    if !photo.isEmpty { suggestion("Describe the photo in one sentence.", icon: "photo") }
                                    if !audio.isEmpty { suggestion("Transcribe this recording.", icon: "waveform") }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding()
                                .background(.background, in: RoundedRectangle(cornerRadius: 20))
                        }
                        if let problem { Text(problem).foregroundStyle(.red) }
                        if running || !answer.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("Answer").font(.headline)
                                    Spacer()
                                    if running { ProgressView().controlSize(.small) }
                                    else {
                                        Button {
                                            if reader.speaking { reader.stop() }
                                            else { reader.speak(String(formattedAnswer.characters)) }
                                        } label: {
                                            if reader.speaking { Label("Stop reading", systemImage: "stop.circle") }
                                            else { Label("Read aloud", systemImage: "speaker.wave.2") }
                                        }.labelStyle(.iconOnly).disabled(busy).frame(minWidth: 44, minHeight: 44)
                                        ShareLink(item: answer)
                                    }
                                }
                                if answer.isEmpty { Text("Processing on device…").foregroundStyle(.secondary) }
                                else { Text(formattedAnswer).textSelection(.enabled).lineSpacing(4) }
                                if let result {
                                    Button { followUp() } label: {
                                        Label("Follow up", systemImage: "arrowshape.turn.up.left")
                                    }.buttonStyle(.bordered).disabled(busy)
                                    HStack {
                                        Label(String(format: "%.2f s", result.first), systemImage: "bolt")
                                            .accessibilityLabel(Text("First token"))
                                            .accessibilityValue(String(format: "%.2f s", result.first))
                                        Spacer()
                                        Text(String(format: "%.2f s", result.elapsed))
                                        Text(verbatim: "·  \(result.tokens) tokens")
                                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }.padding().background(.background, in: RoundedRectangle(cornerRadius: 20))
                                .id("omni-answer")
                        }
                    }.frame(maxWidth: 650).padding(20)
                }
                .onChange(of: running) { _, active in
                    guard !active, !answer.isEmpty, !typing else { return }
                    withAnimation { scroll.scrollTo("omni-answer", anchor: .top) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(model.entry.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { response in
                if case .success(let url) = response { Task { await attachAudio(url) } }
            }
            .onChange(of: selection) { _, new in
                guard let new else { return }
                Task {
                    preparing = true
                    defer { selection = nil; preparing = false }
                    do {
                        guard let data = try await new.loadTransferable(type: Data.self) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        try await attachPhoto(data)
                    } catch { problem = Failure(error).message }
                }
            }
            .onAppear {
                if !CommandLine.arguments.contains("--bench-omni") {
                    session.prepare(on: model.engine, folder: model.store.home(model.entry))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                if !running { session.releaseModel(on: model.engine) }
            }
            .onDisappear {
                reader.stop()
                job?.cancel()
                recorder.cancel()
                session.releaseModel(on: model.engine)
            }
            #if DEBUG
            .task { await runSample() }
            #endif
        }
    }

    private var formattedAnswer: AttributedString {
        // Keep the streaming path cheap. Render inline emphasis once the answer is complete.
        guard !running, var content = try? AttributedString(markdown: answer,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(answer)
        }
        content.link = nil
        return content
    }

    private func suggestion(_ title: String.LocalizationValue, icon: String) -> some View {
        Button { question = word(title) } label: {
            Label { Text(verbatim: word(title)).multilineTextAlignment(.leading) } icon: { Image(systemName: icon) }
        }
    }

    @ViewBuilder private var attachments: some View {
        if let preview {
            HStack {
                Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 128).clipShape(.rect(cornerRadius: 12))
                Spacer()
                Button { resetConversation(); self.preview = nil; photo = Data() } label: {
                    Label("Remove photo", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }.disabled(busy)
            }
        }
        if !audio.isEmpty {
            HStack {
                Label(String(format: "%.1f s", Double(audio.count) / 64000), systemImage: "waveform")
                Spacer()
                Button { resetConversation(); audio = Data() } label: {
                    Label("Remove audio", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }.disabled(busy)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $selection, matching: .images) {
                Label("Photo", systemImage: "photo")
            }.disabled(busy)
            Button { importing = true } label: { Label("Audio file", systemImage: "waveform") }.disabled(busy)
            Button {
                reader.stop()
                if recorder.recording { recorder.stop(); return }
                Task {
                    if let url = await recorder.record(seconds: 30) {
                        defer { try? FileManager.default.removeItem(at: url) }
                        await attachAudio(url)
                    } else { problem = recorder.failure?.message }
                }
            } label: {
                if recorder.recording { Label("Stop recording", systemImage: "stop.circle.fill").foregroundStyle(.red) }
                else { Label("Record audio", systemImage: "mic") }
            }.disabled(busy && !recorder.recording)
            if recorder.recording { Text(verbatim: "\(recorder.elapsed)s").monospacedDigit() }
            Spacer()
            if preparing { ProgressView() }
            if running {
                Button { job?.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(.borderedProminent)
            } else {
                Button { ask() } label: { Label("Ask Omni", systemImage: "arrow.up") }
                    .buttonStyle(.borderedProminent).disabled(busy || (prompt.isEmpty && photo.isEmpty && audio.isEmpty))
            }
        }.labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle).controlSize(.large)
    }

    private func attachPhoto(_ data: Data) async throws {
        photo = try await media.downsample(data)
        resetConversation()
        guard let provider = CGDataProvider(data: photo as CFData) else { throw CocoaError(.fileReadCorruptFile) }
        if let image = CGImage(width: 384, height: 384, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 1536, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            preview = UIImage(cgImage: image)
        }
        problem = nil
    }

    private func attachAudio(_ url: URL) async {
        preparing = true
        defer { preparing = false }
        do { audio = try await media.prepareAudio(url); resetConversation() }
        catch { problem = Failure(error).message }
    }

    private func resetConversation() {
        reader.stop()
        history.removeAll()
        if question == lastQuestion { question = "" }
        answer = ""
        lastQuestion = ""
        result = nil
        problem = nil
    }

    private func followUp(focus: Bool = true) {
        guard let result else { return }
        reader.stop()
        history = Array((history + [[lastQuestion, result.text]]).suffix(2))
        if question == lastQuestion { question = "" }
        self.result = nil
        answer = ""
        typing = focus
    }

    private func ask() {
        guard !busy else { return }
        reader.stop()
        typing = false
        answer = ""
        result = nil
        problem = nil
        let id = UUID()
        requestID = id
        let fallback = photo.isEmpty ? word("Transcribe this recording.") : word("Describe the attached content.")
        let query = prompt.isEmpty ? fallback : prompt
        lastQuestion = query
        job = Task {
            defer { job = nil }
            do {
                let output = try await session.ask(on: model.engine, folder: model.store.home(model.entry),
                    question: query, history: history, photo: photo, sound: audio, limit: 192) { text in
                    Task { @MainActor in
                        if requestID == id && running { answer = text }
                    }
                }
                result = output
                answer = output.text
            } catch is CancellationError {
                problem = word("Stopped")
            } catch { problem = Failure(error).message }
        }
    }

    #if DEBUG
    private func runSample() async {
        guard CommandLine.arguments.contains("--smoke-omni") else { return }
        do {
            if let data = UIImage(named: "ApxelMark")?.pngData() { try await attachPhoto(data) }
            question = "What letter and colors do you see? Answer in one sentence."
            if CommandLine.arguments.contains("--smoke-omni-audio") {
                audio = try await media.prepareAudio(URL.documentsDirectory.appendingPathComponent("omni-sample.wav"))
                question = "What color is mentioned in the audio and what letter is in the image?"
            }
            if CommandLine.arguments.contains("--bench-omni") {
                try await benchmark()
            } else {
                let follow = CommandLine.arguments.contains("--smoke-omni-followup")
                // Use a detail absent from both attachments so a follow-up
                // cannot answer from the media alone.
                if follow { question = "Our project is called Meadow. " + question }
                ask()
                if follow {
                    await job?.value
                    guard result != nil, !Task.isCancelled else { return }
                    followUp(focus: false)
                    question = "What project name did I mention? Reply with just the name."
                    ask()
                }
            }
        } catch { problem = Failure(error).message }
    }

    private struct Sample: Encodable {
        let firstSeconds: Double
        let totalSeconds: Double
        let tokens: Int
        let thermal: String
        let matchesFirst: Bool
    }

    private struct Report: Encodable {
        let samples: [Sample]
        let peakFootprintBytes: Int64
        let lowPowerMode: Bool
        let hasAudio: Bool
    }

    // Debug launches only. Record timings and process footprint, never media or prompt content.
    private func benchmark() async throws {
        let destination = URL.cachesDirectory.appendingPathComponent("omni-benchmark.json")
        try? FileManager.default.removeItem(at: destination)
        let monitor = Task.detached(priority: .utility) {
            var peak: Int64 = 0
            while !Task.isCancelled {
                if let counters = ProcessCounters.read() {
                    peak = max(peak, counters.footprintBytes)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return peak
        }
        defer { monitor.cancel() }
        var rows: [Sample] = []
        var first: String?
        for _ in 0...10 {
            try Task.checkCancellation()
            ask()
            await job?.value
            guard let result, problem == nil else { return }
            if first == nil { first = result.text }
            rows.append(Sample(firstSeconds: result.first, totalSeconds: result.elapsed,
                               tokens: result.tokens, thermal: DeviceConditions.read().thermal.rawValue,
                               matchesFirst: result.text == first))
        }
        monitor.cancel()
        let report = Report(samples: rows, peakFootprintBytes: await monitor.value,
                            lowPowerMode: DeviceConditions.read().lowPowerMode, hasAudio: !audio.isEmpty)
        try JSONEncoder().encode(report).write(to: destination, options: .atomic)
    }
    #endif
}
