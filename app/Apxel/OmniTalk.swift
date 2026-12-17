import ApxelKit
import SwiftUI
import AVFoundation

/// Voice-processed monitoring during a reply requires explicit opt-in.
struct OmniTalk: View {
    let model: ApxelModel
    let session: OmniSession
    let media: OmniMedia
    var mode: OmniCallMode? = nil
    var memory: MemoryStore? = nil
    @State private var frame: Data?
    @State private var frameTime = 0.0
    @State private var front = true
    @State private var cameraOn = false
    @State private var denied = false
    @State private var connecting = false
    @State private var connection: Task<Void, Never>?
    @State private var saved: UUID?
    @State private var learning: Task<Void, Never>?
    @State private var reviewID = UUID()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var recorder = Recorder()
    @State private var playback = OmniPlayback()
    @State private var live = CallAudio()
    @State private var continuous = false
    @State private var detecting = false
    @State private var turn: Task<Void, Never>?
    @State private var task: Task<Void, Never>?
    @State private var preparation: Task<Void, Never>?
    @State private var status: Status = .ready
    @State private var history: [[String]] = []
    @State private var heard = ""
    @State private var response = ""
    @State private var problem: String?
    @State private var restart = false
    @State private var duplex = false
    @State private var language: OmniSession.SpeechLanguage = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .chinese : .english

    private var example: some View {
        let chinese = language == .chinese
        return VStack(alignment: .leading, spacing: 12) {
            Label("Try saying", systemImage: "quote.bubble").font(.subheadline.bold()).foregroundStyle(.tint)
            Text(verbatim: chinese ? "为什么天空是蓝色的？" : "Why is the sky blue?")
            Divider()
            Text(verbatim: chinese ? "那日落时为什么会变红？" : "Why does it turn red at sunset?")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private enum Status {
        case ready, listening, processing, speaking, waiting

        var title: LocalizedStringKey {
            switch self {
            case .ready: "Ready to talk"
            case .listening: "Listening…"
            case .processing: "Thinking…"
            case .speaking: "Speaking…"
            case .waiting: "Preparing to listen…"
            }
        }
        var symbol: String {
            switch self {
            case .ready: "waveform"
            case .listening: "mic.fill"
            case .processing: "ellipsis"
            case .speaking: "speaker.wave.2.fill"
            case .waiting: "pause.fill"
            }
        }
    }

    var body: some View {
        Group {
            if mode == nil { standardChat }
            else { callScreen }
        }
        .onChange(of: phase) { _, next in
            if next == .background { stop(); if mode != nil { dismiss() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in stop() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            if let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
               reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { stop() }
        }
        .onDisappear { stop() }
    }

    private var callScreen: some View {
        VStack(spacing: 18) {
            HStack {
                Image("ApxelMark").resizable().scaledToFit().frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading) {
                    Text(verbatim: "Apxel · Omni").font(.headline)
                    Text(mode == .video ? word("Video call") : word("Voice call")).font(.caption).opacity(0.8)
                }
                Spacer()
                if memory?.enabled == true {
                    Label("Memory on", systemImage: "brain.head.profile").font(.caption)
                }
            }
            ScrollView {
                VStack(spacing: 15) {
                    if mode == .video {
                        ZStack {
                            RoundedRectangle(cornerRadius: 28).fill(.black.opacity(0.35))
                            if let frame, let image = UIImage(data: frame) {
                                Image(uiImage: image).resizable().scaledToFit()
                                    .scaleEffect(x: front ? -1 : 1, y: 1)
                            } else { Image(systemName: "video.slash").font(.largeTitle) }
                        }.frame(height: 290).clipShape(RoundedRectangle(cornerRadius: 28))
                    } else {
                        Image(systemName: status.symbol)
                            .font(.system(size: 52, weight: .medium))
                            .symbolEffect(.pulse, isActive: task != nil)
                            .frame(width: 154, height: 154)
                            .background(.white.opacity(0.14), in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.2)))
                            .padding(.vertical, 32)
                    }
                    Text(detecting ? "Hearing you…" : status.title).font(.title2.bold())
                    if !heard.isEmpty { Text(verbatim: heard).font(.callout).opacity(0.8) }
                    if !response.isEmpty { Text(verbatim: response).font(.title3.weight(.medium)) }
                    if let saved, let memory, let item = memory.entries.first(where: { $0.id == saved }) {
                        VStack(spacing: 6) {
                            Label("Saved in memory", systemImage: "brain.head.profile").font(.caption)
                            Text(verbatim: item.text).font(.callout)
                            Button("Forget this") { memory.remove(saved); self.saved = nil; history = [] }
                                .buttonStyle(.bordered)
                        }.padding().background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                    }
                    if let problem { Text(problem).foregroundStyle(.orange) }
                    if denied {
                        Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                            .buttonStyle(.bordered)
                    }
                }.frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden)
            if task != nil {
                Text(continuous ? word("Mic on · Pause to finish. Speak to interrupt.") : word("Pause to finish. The mic reopens after the reply."))
                    .font(.subheadline.weight(.medium))
            }
            if mode == .video {
                Text("Omni sees one frame per question. No video is saved.").font(.footnote).opacity(0.8)
            }
            HStack(spacing: 20) {
                if mode == .video {
                    callControl("Switch camera", "arrow.triangle.2.circlepath.camera") {
                        frame = nil
                        front.toggle()
                    }.disabled(!cameraOn)
                }
                if connecting {
                    ProgressView().tint(.white)
                } else if task == nil {
                    callControl("Resume", "mic.fill") { connect() }
                } else if status == .processing || status == .speaking {
                    callControl("Interrupt and speak", "waveform") {
                        if continuous { interruptReply() } else { stop(again: true) }
                    }
                }
                if task != nil {
                    callControl("Pause", "pause.fill") { stop() }
                }
                callControl("End", "phone.down.fill", end: true) { stop(); dismiss() }
            }
        }
        .multilineTextAlignment(.center).padding(.horizontal, 20).padding(.vertical, 18)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [Color(red: 0.26, green: 0.18, blue: 0.60), Color(red: 0.055, green: 0.055, blue: 0.14)],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .task { connect() }
        .privacySensitive()
        .task(id: cameraOn ? (front ? 1 : 2) : 0) {
            if cameraOn { await preview(front: front) }
        }
    }

    private func callControl(_ title: LocalizedStringKey, _ icon: String, end: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3).frame(width: 54, height: 54)
                    .background(end ? Color.red : Color.white.opacity(0.18), in: Circle())
                Text(title).font(.caption).lineLimit(2).minimumScaleFactor(0.75)
            }.frame(maxWidth: 82)
        }.buttonStyle(.plain)
    }

    private func connect() {
        guard task == nil, !connecting else { return }
        denied = false
        connecting = true
        problem = nil
        connection = Task {
            defer { connecting = false }
            guard await AVAudioApplication.requestRecordPermission() else {
                problem = word("Allow microphone access for Apxel in Settings to record audio.")
                denied = true
                return
            }
            guard !Task.isCancelled else { return }
            if mode == .video {
                guard await AVCaptureDevice.requestAccess(for: .video) else {
                    problem = word("Allow camera access in Settings to use live descriptions.")
                    denied = true
                    return
                }
            }
            for _ in 0..<30 where phase != .active {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, phase == .active else { return }
            session.prepare(on: model.engine, folder: model.store.home(model.entry))
            cameraOn = mode == .video
            start(continuing: true)
        }
    }

    private func preview(front facing: Bool) async {
        let camera = CameraFrames()
        camera.start(front: facing)
        defer { camera.stop() }
        for await data in camera.frames {
            guard !Task.isCancelled, cameraOn, facing == front else { return }
            frame = data
            frameTime = ProcessInfo.processInfo.systemUptime
        }
        if !Task.isCancelled && cameraOn && facing == front {
            problem = word("Camera unavailable.")
            stop()
        }
    }

    private var standardChat: some View {
        NavigationStack {
            VStack(spacing: 20) {
                ScrollView {
                    VStack(spacing: 20) {
                        Image(systemName: playback.interrupted ? Status.listening.symbol : status.symbol)
                            .font(.system(size: 40, weight: .medium))
                            .foregroundStyle(.tint)
                            .frame(width: 110, height: 110)
                            .background(.tint.opacity(0.1), in: Circle())
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityHidden(true)
                        Text(playback.interrupted ? Status.listening.title : status.title).font(.title2.bold())
                        if task == nil && heard.isEmpty { example }
                        if recorder.recording { Text(verbatim: "\(recorder.elapsed) s").monospacedDigit() }
                        if !heard.isEmpty {
                            Text(heard).padding().frame(maxWidth: .infinity, alignment: .leading)
                                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
                        }
                        if !response.isEmpty {
                            MarkdownReply(response).equatable()
                        }
                        if let problem { Text(problem).foregroundStyle(.red) }
                    }.padding(.top, 32)
                }
                if task == nil {
                    Toggle(isOn: $duplex) {
                        Label("Interrupt by speaking", systemImage: "waveform.badge.mic")
                            .font(.subheadline.weight(.medium))
                    }
                }
                Group {
                    if duplex {
                        Text("The mic stays on during replies. Speak to interrupt, then pause to send. Echo cancellation requires a supported audio route.")
                    } else {
                        Text("Pause to send. After each short reply the mic turns on again. Tap End to stop. Audio stays on this iPhone.")
                    }
                }
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if task == nil {
                    Picker("Spoken language", selection: $language) {
                        Text(verbatim: "中文").tag(OmniSession.SpeechLanguage.chinese)
                        Text(verbatim: "English").tag(OmniSession.SpeechLanguage.english)
                    }.pickerStyle(.segmented)
                    Button { start() } label: { Label("Start voice chat", systemImage: "mic.fill") }
                        .buttonStyle(.borderedProminent)
                } else {
                    HStack {
                        if !playback.interrupted && (status == .processing || status == .speaking) {
                            Button("Interrupt and speak") { stop(again: true) }
                        }
                        Button("End", role: .destructive) { stop() }.buttonStyle(.borderedProminent)
                    }.buttonStyle(.bordered)
                }
            }
            .controlSize(.large).padding(22)
            .navigationTitle("Voice chat").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { stop(); dismiss() } }
            .onChange(of: language) { _, _ in
                history.removeAll()
                heard = ""
                response = ""
                problem = nil
            }
        }
    }

    private func stop(again: Bool = false) {
        if !again {
            connection?.cancel()
            cameraOn = false
            frame = nil
        }
        learning?.cancel()
        turn?.cancel()
        live.stop()
        detecting = false
        restart = again
        task?.cancel()
        preparation?.cancel()
        recorder.cancel()
        playback.stop()
    }

    private func interruptReply() {
        turn?.cancel()
        turn = nil
        learning?.cancel()
        live.interrupt()
        status = .listening
    }

    private func handsFree(_ input: AsyncStream<Data>) async throws {
        guard var listener = CallSpeech(rate: live.rate) else { throw EngineError.unavailable }
        status = .listening
        defer { interruptReply(); live.stop() }
        for await buffer in input {
            try Task.checkCancellation()
            let system = ProcessInfo.processInfo
            guard live.running, phase != .background else { return }
            if system.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                problem = word("Voice chat paused while this iPhone cools down.")
                return
            }
            for event in listener.append(buffer, playing: live.playing) {
                switch event {
                case .began:
                    interruptReply()
                    problem = nil
                    detecting = true
                case .utterance(let samples):
                    detecting = false
                    status = .processing
                    let rate = live.rate
                    let picture = frame
                    let timestamp = frameTime
                    turn = Task {
                        do {
                            try Task.checkCancellation()
                            let audio = try await media.resampleSpeech(samples, rate: rate)
                            try Task.checkCancellation()
                            try await answerTurn(audio, photo: picture, captured: timestamp, continuous: true)
                            let start = ProcessInfo.processInfo.systemUptime
                            while live.playing {
                                try await Task.sleep(for: .milliseconds(30))
                                if ProcessInfo.processInfo.systemUptime - start > 10 { throw EngineError.unavailable }
                            }
                        } catch is CancellationError { return }
                        catch {
                            guard !Task.isCancelled else { return }
                            live.interrupt()
                            problem = Failure(error).message
                        }
                        if !Task.isCancelled { status = .listening; turn = nil }
                    }
                }
            }
        }
    }

    private func answerTurn(_ audio: Data, photo: Data?, captured: TimeInterval, continuous: Bool) async throws {
        let system = ProcessInfo.processInfo
        heard = ""
        response = ""
        let folder = model.store.home(model.entry)
        let pixels: Data
        if mode == .video {
            guard let frame = photo, system.systemUptime - captured < 2 else {
                problem = word("Camera unavailable.")
                return
            }
            pixels = try await media.downsample(frame, side: system.isLowPowerModeEnabled ? 192 : 256)
        } else { pixels = Data() }
        let transcript = try await session.transcribeTurn(on: model.engine, folder: folder, audio: audio, language: language)
        try Task.checkCancellation()
        heard = transcript
        saved = nil
        let explicit = PersonalMemory.requested(transcript)
        if let explicit, let memory {
            if memory.save(explicit) {
                saved = memory.entries.first?.id
                response = word("Saved in memory")
            } else {
                response = word("Check memory settings to save this preference.")
            }
        } else {
            let prompt = await memory?.personalizedPrompt(transcript) ?? transcript
            try Task.checkCancellation()
            let answer = try await session.replyToTurn(on: model.engine, folder: folder,
                text: prompt, history: history, photo: pixels)
            try Task.checkCancellation()
            response = answer.text
            history.removeFirst(answer.omitted)
            history = Array((history + [[transcript, answer.text]]).suffix(6))
        }
        for try await part in session.voice(on: model.engine, folder: folder, text: String(response.prefix(80))) {
            try Task.checkCancellation()
            if continuous {
                try live.speak(part)
            } else {
                if playback.interrupted { break }
                try playback.enqueue(part, listen: duplex)
            }
            status = .speaking
        }
        guard explicit == nil, let memory, memory.automatic,
              !system.isLowPowerModeEnabled, system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        let version = memory.revision
        learning?.cancel()
        learning = Task {
            guard !Task.isCancelled, phase == .active, memory.revision == version else { return }
            if memory.reflecting {
                let observation = MemoryReflection(session: reviewID, source: .call, observation: .message(transcript))
                let result = try? await memory.reflect(observation) { prompt in
                    try await session.review(prompt, model: model)
                }
                switch result {
                case .create, .update, .reinforce: saved = memory.entries.first?.id
                default: break
                }
            } else if let candidate = PersonalMemory.candidate(transcript) {
                let accepted = try? await session.shouldRemember(candidate, on: model.engine, folder: folder)
                guard accepted == true, !Task.isCancelled, phase == .active, memory.revision == version else { return }
                if memory.save(candidate, source: .call) { saved = memory.entries.first?.id }
            }
        }
    }

    private func start(continuing: Bool = false) {
        guard task == nil, phase == .active else { return }
        problem = nil
        restart = false
        if !continuing {
            history.removeAll()
            heard = ""
            response = ""
        }
        task = Task {
            defer {
                preparation?.cancel()
                playback.stop()
                status = .ready
                task = nil
                if !restart {
                    cameraOn = false
                    frame = nil
                }
                if restart && phase == .active { start(continuing: true) }
            }
            do {
                try Task.checkCancellation()
                guard phase == .active else { return }
                if mode != nil, let input = try? live.connect() {
                    continuous = true
                    defer { continuous = false; detecting = false }
                    try await handsFree(input)
                    return
                }
                var next: ReplyInterruption?
                var pacing = AutomaticPacing()
                while !Task.isCancelled {
                    let system = ProcessInfo.processInfo
                    guard LiveInput.delay(thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled) != nil else {
                        problem = word("Voice chat paused while this iPhone cools down.")
                        return
                    }
                    guard phase == .active else { return }
                    let audio: Data
                    if let input = next {
                        next = nil
                        status = .processing
                        audio = try await media.resampleSpeech(input.samples, rate: input.rate)
                    } else {
                        status = .listening
                        guard let url = await recorder.record(seconds: 30, detectSpeech: true, onPrefix: { pcm in
                            preparation?.cancel()
                            guard !system.isLowPowerModeEnabled && system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
                            preparation = Task {
                                await session.stage(on: model.engine, folder: model.store.home(model.entry), data: pcm, image: false)
                            }
                        }) else {
                            if !Task.isCancelled { problem = recorder.failure?.message }
                            return
                        }
                        status = .processing
                        do {
                            defer { try? FileManager.default.removeItem(at: url) }
                            audio = try await media.prepareAudio(url)
                        }
                    }
                    try Task.checkCancellation()
                    try await answerTurn(audio, photo: frame, captured: frameTime, continuous: false)
                    next = try await playback.drain()
                    if next != nil { continue }
                    try Task.checkCancellation()
                    status = .waiting
                    guard let delay = pacing.delay(thermal: system.thermalState, lowPower: system.isLowPowerModeEnabled) else {
                        problem = word("Voice chat paused while this iPhone cools down.")
                        return
                    }
                    try await Task.sleep(for: .seconds(delay))
                }
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { problem = Failure(error).message } }
        }
    }
}

extension OmniSession {
    func transcribeTurn(on engine: ApxEngine, folder: URL, audio: Data, language: SpeechLanguage) async throws -> String {
        let transcript = try await ask(on: engine, folder: folder,
            question: "",
            history: [], photo: Data(), sound: audio, limit: 128, asr: language) { _ in }
        return transcript.text
    }

    func shouldRemember(_ text: String, on engine: ApxEngine, folder: URL) async throws -> Bool {
        let result = try await ask(on: engine, folder: folder, question: PersonalMemory.judge(text),
            history: [], photo: Data(), sound: Data(), limit: 8) { _ in }
        return PersonalMemory.accepts(result.text, for: text)
    }

    func replyToTurn(on engine: ApxEngine, folder: URL, text: String, history: [[String]], photo: Data = Data()) async throws -> OmniAnswer {
        try await ask(on: engine, folder: folder,
            question: text + (text.contains(where: { "一"..."鿿" ~= $0 }) ? "\n请只用一句简短的中文回答。" : "\nAnswer in one short sentence without formatting."),
            history: history, photo: photo, sound: Data(), limit: 48) { _ in }
    }
}
