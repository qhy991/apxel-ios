import ApxelKit
import SwiftUI
import AVFoundation

/// Voice-processed monitoring during a reply requires explicit opt-in.
struct OmniTalk: View {
    let model: ApxelModel
    let session: OmniSession
    let media: OmniMedia
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var recorder = Recorder()
    @State private var playback = OmniPlayback()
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
                            Text(response).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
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
                        if playback.interrupted {
                            Button("Send now") { playback.sendInterruption() }
                        } else if recorder.recording {
                            Button("Send now") { recorder.stop() }
                        } else if status == .processing || status == .speaking {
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
            .onChange(of: phase) { _, next in if next == .background { stop() } }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in stop() }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
                if let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                   reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { stop() }
            }
            .onDisappear { stop() }
        }
    }

    private func stop(again: Bool = false) {
        restart = again
        task?.cancel()
        preparation?.cancel()
        recorder.cancel()
        playback.stop()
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
                if restart && phase == .active { start(continuing: true) }
            }
            do {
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
                    heard = ""
                    response = ""
                    let folder = model.store.home(model.entry)
                    let transcript = try await session.transcribeTurn(on: model.engine, folder: folder, audio: audio, language: language)
                    try Task.checkCancellation()
                    heard = transcript
                    let answer = try await session.replyToTurn(on: model.engine, folder: folder, text: transcript, history: history)
                    try Task.checkCancellation()
                    response = answer.text
                    history.removeFirst(answer.omitted)
                    history = Array((history + [[transcript, answer.text]]).suffix(6))
                    for try await part in session.voice(on: model.engine, folder: folder, text: String(answer.text.prefix(80))) {
                        try Task.checkCancellation()
                        if playback.interrupted { break }
                        try playback.enqueue(part, listen: duplex)
                        status = .speaking
                    }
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

    func replyToTurn(on engine: ApxEngine, folder: URL, text: String, history: [[String]]) async throws -> OmniAnswer {
        try await ask(on: engine, folder: folder,
            question: text + (text.contains(where: { "一"..."鿿" ~= $0 }) ? "\n请只用一句简短的中文回答。" : "\nAnswer in one short sentence without formatting."),
            history: history, photo: Data(), sound: Data(), limit: 48) { _ in }
    }
}
