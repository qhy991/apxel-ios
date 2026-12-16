import ApxelKit
import SwiftUI
import UIKit

/// What a script starts with `--speak`: one sentence, spoken by the placed
/// speech model, into a WAV file in the app's folder. This page replaces the
/// tabs for that launch; a launch without `--speak` never shows it.
///
/// The run does not end the process. A script decides when it is over, and
/// reads the report and the WAV from the app's container.
///
/// The row names are the app's own words and follow the device language. The
/// stage line is the package's log text and is shown as the package wrote it.
struct SpeechView: View {
    let request: SpeechArguments
    let selection: ModelArguments

    /// The engine belongs to the run. It is made once, when the view is first
    /// built, and nothing touches it until the run starts.
    @State private var engine = makeEngine()
    @State private var runner: SpeechRun?
    @State private var stage = "not started"
    @State private var result: SpeechResult?
    @State private var failure: Failure?

    var body: some View {
        NavigationStack {
            List {
                switch request {
                case .absent:
                    EmptyView()
                case .invalid(let reason):
                    Panel("Speech", note: "The launch arguments were not understood, so nothing ran.") {
                        FailureLine(failure: .system(reason))
                    }
                case .plan(let plan):
                    Panel("Speech", note: "One sentence, one voice, one 16-bit PCM WAV file at 24 kHz mono.") {
                        SourcedRow(name: word("run"), value: plan.name,
                                   source: word("the report and the WAV are named after it"))
                        SourcedRow(name: word("model"), value: selection.chosen?.displayName ?? "",
                                   source: selection.reason ?? "")
                        SourcedRow(name: word("voice"), value: plan.voice,
                                   source: word("the family's own voice name"))
                        SourcedRow(name: word("seed"), value: "\(plan.seed)",
                                   source: word("the same seed speaks the same waveform"))
                        SourcedRow(name: word("text"), value: plan.text,
                                   source: word("one line, up to \(SpeechPlan.longestText) characters"))
                    }
                    FailureLine(failure: failure)
                    Panel("Stage") {
                        Text(stage).font(.footnote)
                    }
                    if let result {
                        Panel("Result") {
                            SourcedRow(name: word("status"), value: speechStatusText(result.status),
                                       source: word("the last line of the report"))
                            SourcedRow(name: word("report"), value: result.reportURL.lastPathComponent,
                                       source: result.reportURL.path)
                            SourcedRow(name: word("wav"), value: result.wavURL.lastPathComponent,
                                       source: result.wavURL.path)
                        }
                        if let speech = result.speech {
                            Panel("Waveform",
                                  note: "The engine's own readings, written into the report as it ran.") {
                                SpeechRows(speech: speech)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Speak")
            .task { await start() }
        }
    }

    private func start() async {
        guard case .plan(let plan) = request, runner == nil else { return }
        guard let entry = selection.chosen else {
            failure = .system(selection.reason ?? "the launch named no model")
            return
        }
        let run = SpeechRun(engine: engine, store: ModelStore(root: ModelStore.defaultRoot()),
                            entry: entry, plan: plan, directory: SpeechRun.defaultDirectory())
        runner = run
        // A locked screen suspends the process, and a suspended process stops
        // the GPU work: the screen stays awake for as long as the run does.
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
