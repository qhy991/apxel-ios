import ApxelKit
import SwiftUI
import UIKit

/// What a script starts with `--transcribe`: one WAV file the Speak tab wrote,
/// read to text by the placed transcription model. This page replaces the tabs
/// for that launch; a launch without `--transcribe` never shows it.
///
/// The run does not end the process. A script decides when it is over, and reads
/// the report, the transcript and the resampled audio from the app's container.
///
/// The row names are the app's own words and follow the device language. The
/// stage line is the package's log text and is shown as the package wrote it.
struct TranscriptionView: View {
    let request: TranscriptionArguments
    let selection: ModelArguments

    /// The engine belongs to the run. It is made once, when the view is first
    /// built, and nothing touches it until the run starts.
    @State private var engine = makeEngine()
    @State private var recorder = Recorder()
    @State private var runner: TranscriptionRun?
    @State private var stage = "not started"
    @State private var result: TranscriptionResult?
    @State private var failure: Failure?

    var body: some View {
        NavigationStack {
            List {
                switch request {
                case .absent:
                    EmptyView()
                case .invalid(let reason):
                    Panel("Transcribe", note: "The launch arguments were not understood, so nothing ran.") {
                        FailureLine(failure: .system(reason))
                    }
                case .recording, .plan:
                    if recorder.recording {
                        Button("Stop and transcribe · \(recorder.elapsed)s", role: .destructive) { recorder.stop() }
                    }
                    if let plan = runner?.plan {
                        Panel("Transcribe", note: "One WAV file, read to text at 16 kHz mono.") {
                            SourcedRow(name: word("run"), value: plan.name,
                                       source: word("the report and the transcript are named after it"))
                            SourcedRow(name: word("model"), value: selection.chosen?.displayName ?? "",
                                       source: selection.reason ?? "")
                            SourcedRow(name: word("audio"), value: plan.wav.lastPathComponent,
                                       source: word("language") + " · " + plan.language)
                        }
                    }
                    FailureLine(failure: failure)
                    Panel("Stage") {
                        Text(stage).font(.footnote)
                    }
                    if let result {
                        Panel("Result") {
                            SourcedRow(name: word("status"), value: transcriptionStatusText(result.status),
                                       source: word("the last line of the report"))
                            SourcedRow(name: word("report"), value: result.reportURL.lastPathComponent,
                                       source: result.reportURL.path)
                            SourcedRow(name: word("transcript"), value: result.textURL.lastPathComponent,
                                       source: result.textURL.path)
                        }
                        if let text = result.text, !text.isEmpty {
                            Panel("Text") {
                                Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if let report = result.report {
                            Panel("Timing",
                                  note: "The engine's own readings, written into the report as it ran.") {
                                TranscriptionRows(report: report)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Transcribe")
            .task { await start() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                recorder.cancel()
            }
        }
    }

    private func start() async {
        guard runner == nil else { return }
        guard let entry = selection.chosen else {
            failure = .system(selection.reason ?? "the launch named no model")
            return
        }
        let plan: TranscriptionPlan
        switch request {
        case .plan(let existing): plan = existing
        case .recording(let name, let seconds, let language):
            guard let wav = await recorder.record(seconds: seconds),
                  let take = TranscriptionPlan(name: name, wav: wav, language: language) else {
                failure = recorder.failure
                return
            }
            plan = take
        default: return
        }
        let run = TranscriptionRun(engine: engine, store: ModelStore(root: ModelStore.defaultRoot()),
                                   entry: entry, plan: plan, directory: TranscriptionRun.defaultDirectory())
        runner = run
        // A locked screen suspends the process, and a suspended process stops the
        // GPU work: the screen stays awake for as long as the run does.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        let watching = Task { @MainActor in
            while !Task.isCancelled {
                stage = run.stage
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        result = await run.run()
        watching.cancel()
        stage = run.stage
    }
}
