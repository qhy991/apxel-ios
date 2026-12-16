import ApxelKit
import PhotosUI
import SwiftUI

struct OmniView: View {
    let model: ApxelModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var session = OmniSession()
    @State private var media = OmniMedia()
    @State private var recorder = Recorder()
    @State private var reader = OmniReader()
    @State private var voice = OmniPlayback()
    @State private var previewPCM: Data?
    @State private var voiceJob: Task<Void, Never>?
    @State private var history: [[String]] = []
    @State private var lastQuestion = ""
    @State private var selection: PhotosPickerItem?
    @State private var camera = false
    @State private var talk = false
    @State private var importing = false
    @State private var preparing = false
    @State private var preview: UIImage?
    @State private var photo = Data()
    @State private var audio = Data()
    @State private var question = ""
    @State private var answer = ""
    @State private var result: OmniAnswer?
    @State private var problem: String?
    @State private var staging: Task<Void, Never>?
    @AppStorage("omniCompactKV") private var compactKV = false
    @AppStorage("omniCompactVision") private var compact = false
    @AppStorage("omniQuickVision") private var quick = false
    @State private var job: Task<Void, Never>?
    @State private var requestID = UUID()
    @FocusState private var typing: Bool

    private var running: Bool { job != nil }
    private var busy: Bool { running || preparing || recorder.busy || voiceJob != nil }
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
                            if photo.isEmpty {
                                Picker("Photo detail", selection: Binding(get: { compact ? 192 : (quick ? 256 : 384) }, set: {
                                    compact = $0 == 192
                                    quick = $0 == 256
                                })) {
                                    Text("Compact · 192 px").tag(192)
                                    Text("Fast · 256 px").tag(256)
                                    Text("Detailed · 384 px").tag(384)
                                }.pickerStyle(.menu).disabled(busy)
                            }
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
                        Text("Tap Follow up to include up to six previous exchanges. Changing attachments starts fresh. Audio limit is 30 seconds.")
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
                                            if reader.speaking { stopReading() }
                                            else { stopReading(); reader.speak(String(formattedAnswer.characters)) }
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
                                    voiceControls
                                    if result.omitted > 0 {
                                        Text("Older messages were left out to fit the context window.")
                                            .font(.footnote).foregroundStyle(.secondary)
                                    }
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
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        staging?.cancel()
                        stopReading()
                        typing = false
                        talk = true
                    } label: { Label("Voice chat", systemImage: "waveform.circle") }.disabled(busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("8-bit media cache", isOn: $compactKV)
                        Text("Saves memory on long attachments. Follow-up answers may vary.")
                    } label: { Label("Omni settings", systemImage: "slider.horizontal.3") }
                    .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $talk) {
                OmniTalk(model: model, session: session, media: media)
            }
            .sheet(isPresented: $camera) {
                OmniCamera(model: model, session: session, media: media) { data in
                    Task {
                        preparing = true
                        defer { preparing = false }
                        do { try await attachPhoto(data) }
                        catch { problem = Failure(error).message }
                    }
                }
            }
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
                if !running && voiceJob == nil { staging?.cancel(); session.releaseModel(on: model.engine) }
            }
            .onChange(of: phase) { _, next in
                if next == .background {
                    staging?.cancel()
                    voiceJob?.cancel()
                    recorder.cancel()
                    job?.cancel()
                    stopReading()
                    session.releaseModel(on: model.engine)
                } else if next == .active && !CommandLine.arguments.contains("--bench-omni") {
                    session.prepare(on: model.engine, folder: model.store.home(model.entry))
                }
            }
            .onDisappear {
                stopReading()
                voiceJob?.cancel()
                job?.cancel()
                staging?.cancel()
                recorder.cancel()
                session.releaseModel(on: model.engine)
            }
            #if DEBUG || OMNI_BENCH
            .task { await runSample() }
            #endif
        }
    }

    private func stopReading() {
        reader.stop()
        voice.stop()
    }

    private var voiceControls: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let voiceJob {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel voice preview") { voiceJob.cancel(); voice.stop() }
                }
            } else {
                Button {
                    let wasPlaying = voice.isPlaying
                    stopReading()
                    if wasPlaying { return }
                    let sample = String(formattedAnswer.characters.prefix(80))
                    problem = nil
                    voiceJob = Task {
                        defer { voiceJob = nil }
                        do {
                            if let previewPCM {
                                try voice.enqueue(previewPCM)
                            } else {
                                var pcm = Data()
                                for try await part in session.voice(on: model.engine, folder: model.store.home(model.entry), text: sample) {
                                    try Task.checkCancellation()
                                    try voice.enqueue(part)
                                    pcm.append(part)
                                }
                                try Task.checkCancellation()
                                previewPCM = pcm
                            }
                            voice.finish()
                        } catch is CancellationError { voice.stop() }
                        catch { voice.stop(); problem = Failure(error).message }
                    }
                } label: {
                    if voice.isPlaying { Label("Stop reading", systemImage: "stop.circle") }
                    else { Label("Omni voice preview", systemImage: "waveform.circle") }
                }.disabled(busy)
            }
            Text("Experimental · First 6 seconds or less, in English or Chinese. Words may vary.")
                .font(.caption).foregroundStyle(.secondary)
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
                Button { staging?.cancel(); resetConversation(); self.preview = nil; photo = Data() } label: {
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
        HStack(spacing: 6) {
            PhotosPicker(selection: $selection, matching: .images) {
                Label("Photo", systemImage: "photo")
            }.disabled(busy)
            Button { staging?.cancel(); stopReading(); typing = false; camera = true } label: {
                Label("Camera", systemImage: "camera")
            }.disabled(busy)
            Button { importing = true } label: { Label("Audio file", systemImage: "waveform") }.disabled(busy)
            Button {
                stopReading()
                if recorder.recording { recorder.stop(); return }
                Task {
                    if let url = await recorder.record(seconds: 30, onPrefix: { stage($0, image: false) }) {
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
            if preparing { ProgressView().controlSize(.small) }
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
        let flags = CommandLine.arguments
        let bench = flags.contains("--bench-omni")
        let side = bench ? (flags.contains("--bench-compact") ? 192 : (flags.contains("--bench-fast") ? 256 : 384))
                         : (compact ? 192 : (quick ? 256 : 384))
        photo = try await media.downsample(data, side: side)
        if !bench && audio.isEmpty { stage(photo, image: true) }
        resetConversation()
        guard let provider = CGDataProvider(data: photo as CFData) else { throw CocoaError(.fileReadCorruptFile) }
        if let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            preview = UIImage(cgImage: image)
        }
        problem = nil
    }

    private func stage(_ data: Data, image: Bool) {
        staging?.cancel()
        guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        staging = Task {
            if image {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, !busy, !camera, audio.isEmpty else { return }
            }
            await session.stage(on: model.engine, folder: model.store.home(model.entry), data: data, image: image)
        }
    }

    private func attachAudio(_ url: URL) async {
        preparing = true
        defer { preparing = false }
        do { audio = try await media.prepareAudio(url); resetConversation() }
        catch { problem = Failure(error).message }
    }

    private func resetConversation() {
        stopReading()
        history.removeAll()
        if question == lastQuestion { question = "" }
        answer = ""
        lastQuestion = ""
        previewPCM = nil
        result = nil
        problem = nil
    }

    private func followUp(focus: Bool = true) {
        guard let result else { return }
        stopReading()
        history = Array((history + [[lastQuestion, result.text]]).suffix(6))
        if question == lastQuestion { question = "" }
        previewPCM = nil
        self.result = nil
        answer = ""
        typing = focus
    }

    private func ask() {
        guard !busy else { return }
        stopReading()
        typing = false
        answer = ""
        previewPCM = nil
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
                if output.omitted > 0 {
                    history.removeFirst(output.omitted)
                }
                result = output
                answer = output.text
            } catch is CancellationError {
                problem = word("Stopped")
            } catch { problem = Failure(error).message }
        }
    }

    #if DEBUG || OMNI_BENCH
    private func runSample() async {
        guard CommandLine.arguments.contains("--smoke-omni") else { return }
        do {
            if CommandLine.arguments.contains("--show-voice-chat") {
                talk = true
                return
            }
            if CommandLine.arguments.contains("--smoke-dialog") {
                let folder = model.store.home(model.entry)
                let zh = CommandLine.arguments.contains("--zh-voice")
                let sample = zh ? "晴天的天空是什么颜色？" : "What color is the sky?"
                var pcm = Data()
                for try await part in session.voice(on: model.engine, folder: folder, text: sample) {
                    pcm.append(part)
                }
                if CommandLine.arguments.contains("--smoke-interrupt") {
                    // Feed synthetic speech to the tap detector without using the microphone.
                    guard var input = ReplyInterruption(rate: 24_000) else { throw EngineError.unavailable }
                    let padding = Data(count: 24_000 * 4)
                    let signal = padding + pcm + padding + padding
                    for index in stride(from: 0, to: signal.count, by: 4096) {
                        input.append(signal.subdata(in: index..<min(signal.count,index+4096)))
                    }
                    guard input.started && input.finished else { throw EngineError.refused("Speech was not detected") }
                    pcm = input.samples
                }
                let heard = try await session.transcribeTurn(on: model.engine, folder: folder,
                                                           audio: try await media.resampleSpeech(pcm), language: zh ? .chinese : .english)
                let reply = try await session.replyToTurn(on: model.engine, folder: folder, text: heard, history: [])
                pcm.removeAll()
                for try await part in session.voice(on: model.engine, folder: folder, text: String(reply.text.prefix(80))) {
                    pcm.append(part)
                }
                let spoken = try await session.transcribeTurn(on: model.engine, folder: folder,
                                                             audio: try await media.resampleSpeech(pcm), language: zh ? .chinese : .english)
                question = heard
                answer = reply.text + "\n\n" + spoken
                return
            }
            if CommandLine.arguments.contains("--smoke-frames") {
                let red = [UInt32](repeating: 0xff0000ff, count: 65536)
                let blue = [UInt32](repeating: 0xffff0000, count: 65536)
                photo = (red + blue).withUnsafeBytes { Data($0) }
                question = "Name the two colors in order, first image then second image."
                ask()
                return
            }
            if CommandLine.arguments.contains("--smoke-voice") {
                let zh = CommandLine.arguments.contains("--zh-voice")
                let sample = zh ? "今天的天空是蓝色的。" : "The sky is blue."
                let start = ProcessInfo.processInfo.systemUptime
                var pcm = Data()
                var arrivals: [Double] = []
                for try await part in session.voice(on: model.engine, folder: model.store.home(model.entry), text: sample) {
                    arrivals.append(ProcessInfo.processInfo.systemUptime - start)
                    pcm.append(part)
                }
                let dest = URL.cachesDirectory.appendingPathComponent("omni-voice-timing.json")
                try JSONEncoder().encode(arrivals).write(to: dest, options: .atomic)
                audio = try await media.resampleSpeech(pcm)
                question = zh ? "请逐字转写录音中的中文，不要翻译。" : "Transcribe the recording."
                ask()
                return
            }
            if let data = UIImage(named: "ApxelMark")?.pngData() { try await attachPhoto(data) }
            question = "What letter and colors do you see? Answer in one sentence."
            if CommandLine.arguments.contains("--smoke-omni-audio") {
                audio = try await media.prepareAudio(URL.documentsDirectory.appendingPathComponent("omni-sample.wav"))
                if CommandLine.arguments.contains("--smoke-stream") {
                    for length in stride(from: 352_000, to: audio.count, by: 327_680) {
                        await session.stage(on: model.engine, folder: model.store.home(model.entry),
                                            data: audio.prefix(length), image: false)
                    }
                }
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
        let preparationSeconds: Double
        let elapsedSeconds: Double
        let footprintBytes: Int64?
        let batteryLevel: Float?
        let externalPower: Bool?
        let matchesFirst: Bool
    }

    private struct Report: Encodable {
        let samples: [Sample]
        let peakFootprintBytes: Int64
        let lowPowerMode: Bool
        let hasAudio: Bool
        let photoSide: Int
        let changingPixels: Bool
        let stagedPhoto: Bool
        let paced: Bool
        let stoppedForHeat: Bool
        let initialThermal: String
        let finalThermal: String
    }

    // Debug or explicitly instrumented builds only. Record timings and process footprint, never media or prompt content.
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
        let flags = CommandLine.arguments
        let staged = flags.contains("--bench-stage") && audio.isEmpty
        let fresh = flags.contains("--bench-new-photos") || staged
        if staged { session.prepare(on: model.engine, folder: model.store.home(model.entry)) }
        let endurance = flags.contains("--bench-endurance")
        let paced = flags.contains("--bench-paced") || endurance
        let device = UIDevice.current
        let monitoring = device.isBatteryMonitoringEnabled
        let idle = UIApplication.shared.isIdleTimerDisabled
        if endurance { UIApplication.shared.isIdleTimerDisabled = true }
        defer { if endurance { UIApplication.shared.isIdleTimerDisabled = idle } }
        if endurance { device.isBatteryMonitoringEnabled = true }
        defer { if endurance { device.isBatteryMonitoringEnabled = monitoring } }
        let initialThermal = DeviceConditions.read().thermal.rawValue
        let began = ProcessInfo.processInfo.systemUptime
        var pacing = AutomaticPacing()
        let count = endurance ? 72 : paced ? 40 : (flags.contains("--bench-sustained") ? 100 : 11)
        for i in 0..<count {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState != .background else { return }
            if paced && i > 0 {
                let system = ProcessInfo.processInfo
                guard let delay = pacing.delay(thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled) else { break }
                try await Task.sleep(for: .seconds(delay))
            }
            if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { break }
            if fresh, !photo.isEmpty {
                // One channel of a corner pixel changes, invalidating the image cache.
                photo[0] &+= 1
            }
            let start = ProcessInfo.processInfo.systemUptime
            if staged {
                await session.stage(on: model.engine, folder: model.store.home(model.entry), data: photo, image: true)
            }
            let preparation = ProcessInfo.processInfo.systemUptime - start
            try Task.checkCancellation()
            ask()
            await job?.value
            guard let result, problem == nil else { return }
            if first == nil { first = result.text }
            rows.append(Sample(firstSeconds: result.first, totalSeconds: result.elapsed,
                               tokens: result.tokens, thermal: DeviceConditions.read().thermal.rawValue,
                               preparationSeconds: preparation,
                               elapsedSeconds: ProcessInfo.processInfo.systemUptime - began,
                               footprintBytes: ProcessCounters.read()?.footprintBytes,
                               batteryLevel: endurance && device.batteryLevel >= 0 ? device.batteryLevel : nil,
                               externalPower: endurance && device.batteryState != .unknown ? device.batteryState != .unplugged : nil,
                               matchesFirst: result.text == first))
        }
        monitor.cancel()
        let report = Report(samples: rows, peakFootprintBytes: max(await monitor.value, rows.compactMap { $0.footprintBytes }.max() ?? 0),
                            lowPowerMode: DeviceConditions.read().lowPowerMode, hasAudio: !audio.isEmpty,
                            photoSide: Int(Double(photo.count / 4).squareRoot()), changingPixels: fresh,
                            stagedPhoto: staged, paced: paced, stoppedForHeat: rows.count < count,
                            initialThermal: initialThermal, finalThermal: DeviceConditions.read().thermal.rawValue)
        try JSONEncoder().encode(report).write(to: destination, options: .atomic)
    }
    #endif
}
