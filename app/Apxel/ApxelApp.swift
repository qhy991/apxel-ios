import ApxelKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct ApxelApp: App {
    init() {
        UNUserNotificationCenter.current().delegate = MonthlyReports.shared
    }

    @State private var showingBenchmark = CommandLine.arguments.contains("--bench-ocr") ||
        CommandLine.arguments.contains("--bench-whisper-encoder")

    #if DEBUG
    @State private var showingCheck = true
    #endif

    var body: some Scene {
        WindowGroup {
            if showingBenchmark {
                InferenceBenchmarkView { showingBenchmark = false }
            } else {
                #if DEBUG
                if showingCheck, let index = CommandLine.arguments.firstIndex(of: "--assistant-check"),
                   CommandLine.arguments.indices.contains(index + 1),
                   LaunchName.isValid(CommandLine.arguments[index + 1]) {
                    AssistantCheck(name: CommandLine.arguments[index + 1]) { showingCheck = false }
                } else {
                    RootView().tint(.apxel)
                }
                #else
                RootView().tint(.apxel)
                #endif
            }
        }
        .backgroundTask(.appRefresh(AgentAlerts.refreshID)) {
            await AgentAlerts.shared.background()
        }
        .backgroundTask(.appRefresh(ExpenseTracker.refreshID)) {
            await ExpenseTracker.shared.refresh(background: true)
        }
    }
}

/// Launch-only workload for Instruments. A separate root keeps the real inbox,
/// model store and photo library out of the measurement.
private struct InferenceBenchmarkView: View {
    let exit: () -> Void
    private let whisper = CommandLine.arguments.contains("--bench-whisper-encoder")
    private let preferANE = CommandLine.arguments.contains("--whisper-prefer-ane")
    private var title: String {
        if whisper { return "Whisper · " + (preferANE ? "Prefer ANE" : "Automatic") }
        return "Vision OCR · " + VisionOCR.Policy.current.rawValue
    }

    @State private var result = ""
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 24) {
            Text(verbatim: title).font(.title2.bold())
            if result.isEmpty {
                ProgressView()
            } else {
                ScrollView {
                    Text(verbatim: result).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
            Button("Done", action: exit).buttonStyle(.borderedProminent)
        }
        .padding()
        .task(id: phase) {
            guard phase == .active, result.isEmpty else { return }
            do {
                let args = CommandLine.arguments
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data: Data
                let filename: String
                if whisper {
                    let folder = URL.cachesDirectory.appendingPathComponent("WhisperBench")
                    guard ["Encoder.mlpackage", "Encoder.packed"].contains(where: {
                        FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
                    }) else {
                        result = "Install one encoder in Library/Caches/WhisperBench/. See docs/ane.zh-CN.md."
                        return
                    }
                    let report = try await WhisperEncoderBenchmark().run(
                        folder: folder, preferANE: preferANE, inspect: args.contains("--whisper-plan"),
                        sustained: args.contains("--whisper-sustained"))
                    data = try encoder.encode(report)
                    filename = "whisper-\(report.positions)-\(report.configuration).json"
                } else {
                    let report = try await OCRBenchmark().run(.current, sustained: args.contains("--ocr-sustained"))
                    data = try encoder.encode(report)
                    filename = "ocr-" + report.policy + ".json"
                }
                try Task.checkCancellation()
                result = String(decoding: data, as: UTF8.self)
                try data.write(to: URL.cachesDirectory.appendingPathComponent(filename), options: .atomic)
            } catch {
                if !Task.isCancelled { result = error.localizedDescription }
            }
        }
    }
}

/// The tabs, and the models they share.
///
/// The tabs hold one model of each kind the manifest has: a chat model, which is
/// opened and decoded turn by turn, and a speech model, which speaks one sentence
/// at a time and is never opened. Each page that talks to a model is built only
/// once that model is placed, so the tab bar follows what is on the phone:
/// Deploy and About always, Chat and Capability with a chat model, Speak with a
/// speech model.
///
/// Nothing is read and no thread starts until the first frame is up and `task`
/// runs. A simulator build links no engine, and the screens then say so instead
/// of showing a number.
///
/// A launch with `--measure` shows the measurement page instead of the tabs, and
/// one with `--speak` shows the scripted speech page. The tabs and their models
/// are not built for either, so the engine the run uses is the only one.
///
/// `--model <id>` picks the model a launch works on and the model the Deploy
/// page opens with; the manifest holds both. A launch with `--import <folder>`
/// shows the tabs and, after the first frame, imports that model's files from
/// that folder in Documents. It names the model whose files it wants, and it may
/// name either kind, because an import copies files and opens nothing.
struct RootView: View {
    enum Screen: String, CaseIterable {
        case assistant = "Assistant"
        case deploy = "Deploy"
        case chat = "Chat"
        case capability = "Capability"
        case speak = "Speak"
        case transcribe = "Transcribe"
        case about = "About"
    }

    private let request: MeasurementArguments
    private let speechRequest: SpeechArguments
    private let transcriptionRequest: TranscriptionArguments
    private let importRequest: ImportArguments
    private let selection: ModelArguments
    /// Nil for a measurement or speech launch, and nil for a manifest without a
    /// model of that kind.
    @State private var chats: [ApxelModel] = []
    @State private var classifiers: [ApxelModel] = []
    @State private var omni: ApxelModel?
    @State private var presentingTool = false
    @State private var activeID = ""
    @State private var confirmSwitch = false

    private var chat: ApxelModel? {
        chats.first { $0.entry.id == activeID } ?? chats.first
    }

    private var models: [ApxelModel] {
        chats + classifiers + [speech, transcription, omni].compactMap { $0 }
    }

    private func activate(_ next: ApxelModel) {
        guard next.isPlaced else { return }
        if next !== chat {
            guard chat?.busy != true else { return }
            chat?.closeModel()
            activeID = next.entry.id
        }
        UserDefaults.standard.set(next.entry.id, forKey: "activeChat")
        screen = .chat
    }

    @State private var speech: ApxelModel?
    @State private var transcription: ApxelModel?
    /// Which of the manifest's models the Deploy page shows, by id.
    @State private var deploying: String
    @State private var aboutPresented = false
    @State private var screen: Screen = .assistant
    @Environment(\.scenePhase) private var appPhase
    @State private var reports = MonthlyReports.shared
    @State private var alerts = AgentAlerts.shared
    @State private var inbox = InboxStore()
    @State private var assistant = AssistantSession(store: AssistantCalendar())
    @State private var assistantScheduler = AssistantScheduler(engine: makeEngine())
    @State private var assistantWorking = false
    @State private var audioPage: Screen = .speak

    init() {
        let arguments = CommandLine.arguments
        let request = MeasurementArguments(arguments)
        let speech = SpeechArguments(arguments)
        let transcription = TranscriptionArguments(arguments)
        self.request = request
        self.speechRequest = speech
        self.transcriptionRequest = transcription
        self.importRequest = ImportArguments(arguments)
        // A launch that opens a model opens one kind: `--measure` a chat model,
        // `--speak` a speech model, `--transcribe` a transcription model, and one
        // of another kind is refused. The tabs and an `--import` open no model up
        // front, so they work with any kind: the tab screens that talk to a model
        // are built only for the kind each one works with, and an import only
        // copies files.
        let purpose: ModelEntry.Purpose? = if case .absent = request, case .absent = speech,
            case .absent = transcription {
            nil
        } else if case .absent = request, case .absent = speech {
            .transcription
        } else if case .absent = request {
            .speech
        } else {
            .chat
        }
        let selection = ModelArguments(arguments, purpose: purpose)
        self.selection = selection
        _deploying = State(initialValue: selection.chosen?.id
            ?? ModelManifest.defaultEntry(for: .chat)?.id ?? "")
        if case .absent = request, case .absent = speech, case .absent = transcription {
            let store = ModelStore(root: ModelStore.defaultRoot())
            let engine = makeEngine()
            _chats = State(initialValue: ModelManifest.all.filter { $0.purpose == .chat }.map {
                ApxelModel(engine: engine, store: store, entry: $0)
            })
            _classifiers = State(initialValue: ModelManifest.all.filter { $0.purpose == .classification }.map {
                ApxelModel(engine: engine, store: store, entry: $0)
            })
            _omni = State(initialValue: ApxelModel(engine: engine, store: store, entry: ModelManifest.lfm3Omni))
            _speech = State(initialValue: ModelManifest.defaultEntry(for: .speech).map {
                ApxelModel(engine: makeEngine(), store: store, entry: $0)
            })
            _transcription = State(initialValue: ModelManifest.defaultEntry(for: .transcription).map {
                ApxelModel(engine: makeEngine(), store: store, entry: $0)
            })
        }
    }

    var body: some View {
        if case .absent = request {
            if case .absent = speechRequest {
                if case .absent = transcriptionRequest {
                    tabs
                } else {
                    TranscriptionView(request: transcriptionRequest, selection: selection)
                }
            } else {
                SpeechView(request: speechRequest, selection: selection)
            }
        } else {
            MeasurementView(request: request, selection: selection)
        }
    }

    /// The model the Deploy tab shows: the launch's choice while it names one of
    /// the manifest's models, and the first model otherwise.
    private var deployed: ApxelModel? {
        if let selected = models.first(where: { $0.entry.id == deploying }) { return selected }
        return chat ?? speech ?? transcription
    }

    /// Whether an import, a turn or an open is running on any model.
    private var busy: Bool {
        models.contains { $0.busy || $0.downloading }
    }

    /// Which pages the tab bar holds, from what is placed. TabSet owns that
    /// rule; the tests pin it.
    private var tabSet: TabSet {
        TabSet(chatPlaced: chat?.isPlaced ?? false,
               speechPlaced: speech?.isPlaced ?? false,
               transcriptionPlaced: transcription?.isPlaced ?? false)
    }

    /// Whether the page for a screen is built for this launch. A script asks for
    /// one with `--tab`, and a page whose model is not placed is not built.
    private func isBuilt(_ screen: Screen) -> Bool {
        if screen == .capability && chat?.entry != ModelManifest.miniCPM5_15B { return false }
        return tabSet.holds(screen.rawValue)
    }

    // Keep all tools reachable without iOS moving the sixth tab into More.
    private var aboutInToolbar: Bool {
        [Screen.assistant, .deploy, .chat, .capability, .speak, .transcribe].filter(isBuilt).count >= 5
    }

    private var combinedAudio: Bool {
        isBuilt(.capability) && tabSet.speechPlaced && tabSet.transcriptionPlaced
    }

    @ViewBuilder private var tabs: some View {
        if let deployed {
            TabView(selection: Binding(get: { screen }, set: { next in
                if !assistantWorking { screen = next }
            })) {
                AssistantView(session: assistant, scheduler: assistantScheduler, models: models, preferred: chat?.entry.id,
                              working: $assistantWorking, inbox: inbox) { id in
                    if let id { deploying = id }
                    screen = .deploy
                }
                .tabItem { Label("Assistant", systemImage: "sparkles") }
                .tag(Screen.assistant)

                DeployView(model: deployed, models: models, active: chat, showing: $deploying, about: aboutInToolbar ? { aboutPresented = true } : nil) {
                    switch deployed.entry.purpose {
                    case .chat:
                        if deployed !== chat && chat?.messages.isEmpty == false {
                            confirmSwitch = true
                        } else {
                            activate(deployed)
                        }
                    case .classification, .omni:
                        if chat?.messages.isEmpty == false {
                            confirmSwitch = true
                        } else if chat?.busy != true {
                            chat?.closeModel()
                            presentingTool = true
                        }
                    case .speech: audioPage = .speak; screen = .speak
                    case .transcription: audioPage = .transcribe; screen = combinedAudio ? .speak : .transcribe
                    }
                }
                    .tabItem { Label("Deploy", systemImage: "square.and.arrow.down") }
                    .tag(Screen.deploy)
                // A chat model is opened and decoded turn by turn, so the two
                // screens that do that are built once it is placed.
                if let chat, tabSet.holds(Screen.chat.rawValue) {
                    ChatView(model: chat).id(chat.entry.id)
                        .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
                        .tag(Screen.chat)
                }
                if let chat, isBuilt(.capability) {
                    CapabilityView(model: chat)
                        .tabItem { Label("Capability", systemImage: "gauge.with.dots.needle.33percent") }
                        .tag(Screen.capability)
                }
                // A speech model speaks one sentence at a time, so its page is
                // built once it is placed.
                if combinedAudio, let speech, let transcription {
                    VStack(spacing: 0) {
                        Picker("Audio", selection: $audioPage) {
                            Text("Speak").tag(Screen.speak)
                            Text("Transcribe").tag(Screen.transcribe)
                        }.pickerStyle(.segmented).padding(.horizontal)
                        if audioPage == .speak { SpeakView(model: speech) }
                        else { TranscribeView(model: transcription) }
                    }
                    .tabItem { Label("Audio", systemImage: "waveform") }
                    .tag(Screen.speak)
                } else if let speech, tabSet.holds(Screen.speak.rawValue) {
                    SpeakView(model: speech)
                        .tabItem { Label("Speak", systemImage: "waveform") }
                        .tag(Screen.speak)
                }
                // A transcription model reads one WAV at a time, so its page is
                // built once it is placed.
                if !combinedAudio, let transcription, tabSet.holds(Screen.transcribe.rawValue) {
                    TranscribeView(model: transcription)
                        .tabItem { Label("Transcribe", systemImage: "text.bubble") }
                        .tag(Screen.transcribe)
                }
                if !aboutInToolbar {
                    AboutView(model: deployed)
                        .tabItem { Label("About", systemImage: "info.circle") }
                        .tag(Screen.about)
                }
            }
            .confirmationDialog("Switching models clears the current conversation.", isPresented: $confirmSwitch,
                                titleVisibility: .visible) {
                Button("Switch model", role: .destructive) {
                    if [.classification, .omni].contains(deployed.entry.purpose) {
                        chat?.closeModel()
                        presentingTool = true
                    } else {
                        activate(deployed)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $presentingTool) {
                if deployed.entry.purpose == .omni {
                    OmniView(model: deployed)
                } else {
                    ClassificationView(model: deployed)
                }
            }
            .sheet(isPresented: $alerts.presented) {
                AgentAlertsView(alerts: alerts, inbox: inbox, scheduler: assistantScheduler)
            }
            .sheet(isPresented: $reports.presented) {
                ExpenseView(tracker: ExpenseTracker.shared, reports: reports, scheduler: assistantScheduler)
            }
            .sheet(isPresented: $aboutPresented) {
                AboutView(model: deployed).presentationDragIndicator(.visible)
            }
            .task {
                // What is placed is read first, because the tab bar follows it
                // and a tab a script asks for is only built once its model is
                // placed. Reading it after would drop `--tab Speak` on a launch
                // where the model is placed but not yet read.
                for model in models { model.refresh() }
                let explicit = CommandLine.arguments.contains("--model")
                let preferred = explicit ? selection.chosen?.id : UserDefaults.standard.string(forKey: "activeChat")
                let installed = chats.first { $0.entry.id == preferred && $0.isPlaced }
                    ?? chats.first { $0.isPlaced }
                activeID = installed?.entry.id ?? ModelManifest.qwen3_06B.id
                if explicit || CommandLine.arguments.contains("--import") { screen = .deploy }
                if !explicit {
                    deploying = installed?.entry.id ?? models.first { $0.partialBytes > 0 }?.entry.id ?? activeID
                }
                // A script that photographs the screens starts the app with `--tab <name>`.
                // It only picks a tab; it reads no file and starts nothing.
                if let index = CommandLine.arguments.firstIndex(of: "--tab"),
                   index + 1 < CommandLine.arguments.count,
                   let requested = Screen(rawValue: CommandLine.arguments[index + 1]),
                   isBuilt(requested) {
                    if requested == .about && aboutInToolbar { aboutPresented = true }
                    else if requested == .transcribe && combinedAudio { audioPage = .transcribe; screen = .speak }
                    else { screen = requested }
                }
                if CommandLine.arguments.contains("--omni"), let omni, omni.isPlaced {
                    deploying = omni.entry.id
                    screen = .deploy
                    presentingTool = true
                }
                if let reason = selection.reason {
                    deployed.reportFailure(reason)
                }
                switch importRequest {
                case .absent:
                    if CommandLine.arguments.contains("--download"), let selected = selection.chosen,
                       let target = models.first(where: { $0.entry == selected }), explicit {
                        target.download(cellular: false)
                    }
                case .invalid(let reason):
                    deployed.reportFailure(reason)
                case .folder(let name):
                    await importFolder(named: name)
                }
            }
            .onChange(of: appPhase, initial: true) { _, phase in
                guard !CommandLine.arguments.contains(where: { $0.hasPrefix("--") }) else { return }
                if phase == .active {
                    Task {
                        let tracker = ExpenseTracker.shared
                        await tracker.refresh()
                        await reports.sync(ask: tracker.book.entries.contains { !$0.pending })
                    }
                } else if phase == .background {
                    ExpenseTracker.shared.schedule()
                    alerts.schedule()
                }
            }
            .onChange(of: models.map(\.isPlaced)) {
                if chat?.isPlaced != true, let ready = chats.first(where: { $0.isPlaced }) {
                    activeID = ready.entry.id
                }
            }
            .onChange(of: busy || assistantWorking) { _, busy in
                // Opening the model, a turn and an import all outlive the display
                // timeout, and a suspended app may not submit GPU work: the system
                // refuses the command buffer. The screen stays awake for as long
                // as the app is busy.
                UIApplication.shared.isIdleTimerDisabled = busy
            }
        } else {
            // The launch named no model the manifest holds, which the Deploy
            // screen cannot show on its own: there is no model to deploy.
            LaunchProblem(reason: selection.reason ?? "the launch named no model")
        }
    }

    @MainActor private func importFolder(named name: String) async {
        _ = await deployed?.importFolder(named: name)
    }
}

func makeEngine() -> ApxEngine {
    #if APXEL_ENGINE
    // MLX traps during Metal device creation if a direct Xcode installation
    // omitted the shader library. Keep the rest of the app usable.
    guard Bundle.main.url(forResource: "mlx", withExtension: "metallib") != nil else {
        return UnavailableEngine()
    }
    return ApxEngineThread()
    #else
    return UnavailableEngine()
    #endif
}
