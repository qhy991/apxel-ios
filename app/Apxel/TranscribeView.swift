import ApxelKit
import SwiftUI
import UIKit

/// The Transcribe tab: a recording or a synthesized WAV file, read to
/// text by the placed transcription model, in the language it is asked in or the
/// one the model hears.
///
/// Nothing on this page opens a model. The engine reads the placed folder for
/// each run, which is why a second run follows the first without a reload, and
/// why this page works while the chat model is open on another tab.
///
/// The page is built only when a transcription model is placed, so its model is
/// always there; a launch that names no transcription model shows no Transcribe
/// tab.
struct TranscribeView: View {
    let model: ApxelModel

    /// The recordings and synthesized WAV files, newest first, and the one chosen.
    @State private var recorder = Recorder()
    @State private var files: [URL] = []
    @State private var chosen: URL?
    @State private var language = TranscriptionPlan.defaultLanguage
    @State private var running = false
    @State private var stage = "not started"
    @State private var result: TranscriptionResult?
    @State private var failure: Failure?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    FailureLine(failure: failure)
                    pick
                    if running || result != nil { stagePanel }
                    if let result, let report = result.report {
                        textPanel(result)
                        Panel("Timing", note: "The engine's own readings of the run it did.") {
                            TranscriptionRows(report: report)
                        }
                        filesPanel(result)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Transcribe")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { readFiles() }
        .onDisappear { recorder.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            recorder.cancel()
        }
        // A model placed while this page is open has a folder to read: the page
        // is built for the transcription model, which may land from the Deploy tab.
        .onChange(of: model.isPlaced) { _, _ in readFiles() }
    }

    // MARK: - What to transcribe

    private var pick: some View {
        Panel {
            Label(model.entry.displayName, systemImage: "waveform").font(.headline)
            languagePicker.disabled(running || recorder.busy)
            if recorder.recording {
                Button(role: .destructive) { recorder.stop() } label: {
                    Label("Stop and transcribe · \(recorder.elapsed)s", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }.buttonStyle(.borderedProminent)
            } else {
                Button {
                    Task {
                        failure = nil
                        if let take = await recorder.record(seconds: RecordingPlan.longestSeconds) {
                            chosen = take
                            readFiles()
                            await transcribe()
                        } else {
                            failure = recorder.failure
                        }
                    }
                } label: {
                    Label("Record and transcribe", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .disabled(running || recorder.busy || !model.hasEngine)
                Text("Up to \(RecordingPlan.longestSeconds) seconds. Audio stays on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !files.isEmpty {
                Divider()
                LabeledContent("audio") {
                    Picker("audio", selection: $chosen) {
                        ForEach(files, id: \.self) { url in
                            Text(url.lastPathComponent).tag(Optional(url))
                        }
                    }.labelsHidden().disabled(running || recorder.busy)
                }
                Button { Task { await transcribe() } } label: {
                    Label("Transcribe", systemImage: "text.bubble").frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .disabled(running || recorder.busy || chosen == nil)
            }
        }
    }

    private var languagePicker: some View {
        LabeledContent("language") {
            Picker("language", selection: $language) {
                ForEach(TranscriptionLanguages.requestable, id: \.self) { code in
                    Text(code == "auto" ? word("Auto-detect") : Locale.current.localizedString(forLanguageCode: code) ?? code)
                        .tag(code)
                }
            }.labelsHidden()
        }
    }

    private var stagePanel: some View {
        Panel("Stage") {
            Text(transcriptionStageText(stage)).font(.footnote)
        }
    }

    // MARK: - What came out

    private func textPanel(_ result: TranscriptionResult) -> some View {
        Panel("Text", note: "The engine's own transcript, read back from the file it wrote.") {
            if let text = result.text, !text.isEmpty {
                Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No text yet.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func filesPanel(_ result: TranscriptionResult) -> some View {
        Panel("Files", note: "All three are in the app's own folder, and a script pulls them from there.") {
            SourcedRow(name: word("status"), value: transcriptionStatusText(result.status),
                       source: word("the last line of the report"))
            SourcedRow(name: word("transcript"), value: result.textURL.lastPathComponent,
                       source: result.textURL.path)
            SourcedRow(name: word("report"), value: result.reportURL.lastPathComponent,
                       source: result.reportURL.path)
            SourcedRow(name: word("audio"), value: result.audioURL.lastPathComponent,
                       source: result.audioURL.path)
        }
    }

    // MARK: - The run

    private func readFiles() {
        let listed = SpeechRun.wavFiles(in: SpeechRun.defaultDirectory())
        files = listed
        // A file the page already chose stays chosen while it is still there;
        // otherwise the newest one is chosen, so the list is never empty of a choice.
        if let chosen, listed.contains(chosen) { return }
        chosen = listed.first
    }

    private func transcribe() async {
        guard let chosen, !running else { return }
        guard model.isPlaced else {
            failure = .system(word("the model is not placed yet; import it on the Deploy tab"))
            return
        }
        let directory = TranscriptionRun.defaultDirectory()
        guard let name = TranscriptionNaming.available(in: directory) else {
            failure = .system(word("this second already holds \(TranscriptionNaming.namesPerSecond) runs; wait a second and tap again"))
            return
        }
        guard let plan = TranscriptionPlan(name: name, wav: chosen, language: language) else {
            failure = .system(word("this audio and language cannot form a run"))
            return
        }
        let run = TranscriptionRun(engine: model.engine, store: model.store, entry: model.entry,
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
    }
}
