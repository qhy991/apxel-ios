import ApxelKit
import SwiftUI
import UIKit

/// The Speak tab: one sentence, one voice the placed model's own config holds,
/// and the WAV that comes out, played here.
///
/// Nothing on this page opens a model. The engine reads the placed folder for
/// each run, which is why a second run follows the first without a reload, and
/// why this page works while the chat model is open on another tab.
///
/// The page is built only when a speech model is placed, so its model is always
/// there; a launch that names no speech model shows no Speak tab.
struct SpeakView: View {
    let model: ApxelModel

    /// The voices and languages the placed model's own config holds. Nil until
    /// the config is read, and nil for a model whose config names no voices.
    @State private var catalog: SpeechCatalog?
    @State private var sentence = SpeakView.defaultSentence
    @State private var voice = SpeechPlan.defaultVoice
    @State private var language = SpeechPlan.defaultLanguage
    @State private var seed = SpeechPlan.defaultSeed
    @State private var running = false
    @State private var stage = "not started"
    @State private var result: SpeechResult?
    @State private var failure: Failure?
    @State private var player = SpeechPlayer()

    /// What the field holds before a person types: one sentence of the device's
    /// own language, which the model reads in that language.
    static let defaultSentence = String(localized: "Hello. This sentence is spoken by the model on this phone.")

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    FailureLine(failure: failure)
                    compose
                    if running || result != nil { stagePanel }
                    if let result, let speech = result.speech {
                        playback(result)
                        Panel("Waveform", note: "The engine's own readings of the file it wrote.") {
                            SpeechRows(speech: speech)
                        }
                        files(result)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Speak")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { readCatalog() }
        // A model placed while this page is open has a config to read: the page
        // is built for the speech model, which may land from the Deploy tab.
        .onChange(of: model.isPlaced) { _, _ in readCatalog() }
    }

    // MARK: - What to speak

    private var compose: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                Label(model.entry.displayName, systemImage: "waveform").font(.headline)
                TextField("one sentence", text: $sentence, axis: .vertical)
                    .lineLimit(2...5)
                    .padding(12)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                if let catalog {
                    voicePicker(catalog)
                    languagePicker(catalog)
                    HStack {
                        Text("seed")
                        Spacer(minLength: 12)
                        TextField("seed", value: $seed, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 140)
                    }
                    Button { Task { await synthesize() } } label: {
                        Label("Synthesize", systemImage: "speaker.wave.2.fill")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(running || sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Label("The model's config names no voices, so this page cannot offer one to speak with.",
                          systemImage: "speaker.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func voicePicker(_ catalog: SpeechCatalog) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent("voice") {
                Picker("voice", selection: $voice) {
                    ForEach(catalog.voices) { option in
                        Text(option.id).tag(option.id)
                    }
                }.labelsHidden()
            }
            // A dialect voice speaks its dialect when the request asks for
            // Chinese or leaves the language to the model. `eric` and `dylan`
            // of this checkpoint are the two the config marks.
            if let dialect = catalog.voices.first(where: { $0.id == voice })?.dialect {
                Text("this voice speaks \(dialect) when the language is Chinese or auto")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func languagePicker(_ catalog: SpeechCatalog) -> some View {
        LabeledContent("language") {
            Picker("language", selection: $language) {
                ForEach(catalog.languages, id: \.self) { option in
                    Text(option == "auto" ? word("Auto-detect") : option).tag(option)
                }
            }.labelsHidden()
        }
    }

    private var stagePanel: some View {
        Panel("Stage") {
            Text(speechStageText(stage)).font(.footnote)
        }
    }

    // MARK: - What came out

    private func playback(_ result: SpeechResult) -> some View {
        Panel("Playback", note: "The clip starts after the whole file is written, not while it is spoken.") {
            HStack(spacing: 12) {
                Button(player.isPlaying ? String(localized: "Stop") : String(localized: "Play")) {
                    if player.isPlaying {
                        player.stop()
                    } else {
                        player.play(result.wavURL)
                    }
                }
                .buttonStyle(.bordered)
                Text(result.wavURL.lastPathComponent).font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            FailureLine(failure: player.failure.map { Failure.system($0) })
        }
    }

    private func files(_ result: SpeechResult) -> some View {
        Panel("Files", note: "Both are in the app's own folder, and a script pulls them from there.") {
            SourcedRow(name: word("status"), value: speechStatusText(result.status),
                       source: word("the last line of the report"))
            SourcedRow(name: word("report"), value: result.reportURL.lastPathComponent,
                       source: result.reportURL.path)
            SourcedRow(name: word("wav"), value: result.wavURL.lastPathComponent,
                       source: result.wavURL.path)
        }
    }

    // MARK: - The run

    private func readCatalog() {
        guard model.isPlaced else {
            catalog = nil
            return
        }
        let read = SpeechCatalog.read(folder: model.store.home(model.entry))
        catalog = read
        guard let read else { return }
        // A chosen voice that the config does not hold would be refused by the
        // engine; the picker's list is the config's own.
        if !read.voices.contains(where: { $0.id == voice }) {
            voice = read.firstVoice?.id ?? voice
        }
    }

    private func synthesize() async {
        guard let catalog, !running else { return }
        guard model.isPlaced else {
            failure = .system(word("the model is not placed yet; import it on the Deploy tab"))
            return
        }
        let directory = SpeechRun.defaultDirectory()
        guard let name = AudioNaming.available(in: directory) else {
            failure = .system(word("this second already holds \(AudioNaming.namesPerSecond) runs; wait a second and tap again"))
            return
        }
        guard let plan = SpeechPlan(name: name, text: sentence, voice: voice, language: language, seed: seed) else {
            failure = .system(word("\(SpeechPlan.longestText) characters on one line, a voice the config holds, and a whole-number seed"))
            return
        }
        guard catalog.voices.contains(where: { $0.id == voice }) else {
            failure = .system(word("this model's config names no voice named \(voice)"))
            return
        }
        let run = SpeechRun(engine: model.engine, store: model.store, entry: model.entry,
                            plan: plan, directory: directory)
        running = true
        // A locked screen suspends the process, and a suspended process stops the
        // GPU work: the screen stays awake for as long as the run does.
        UIApplication.shared.isIdleTimerDisabled = true
        let watching = Task { @MainActor in
            while !Task.isCancelled {
                stage = run.stage
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        let outcome = await run.run()
        watching.cancel()
        stage = run.stage
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        result = outcome
        failure = outcome.status.reason.map { Failure.system($0) }
        if case .done = outcome.status {
            player.play(outcome.wavURL)
        }
    }
}
