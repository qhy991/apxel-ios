import ApxelKit
import SwiftUI
import UIKit

/// What a script starts with `--measure`: one cold start, measured and written
/// to the app's folder. This page replaces the four tabs for that launch; a
/// launch without `--measure` never shows it.
///
/// The run does not end the process. A script decides when it is over, and
/// reads the report, the samples and the event log from the app's container.
///
/// The system tells the app when it is going to the background, when it comes
/// back and when its window loses or takes the foreground. Those notices are
/// written into the run's event log, because a run that has stopped writing
/// cannot say why, and the notices arrive whether or not it is still working.
///
/// The row names are the app's own words and follow the device language. The
/// stage line is the package's log text, such as "arm forward", and is shown
/// as the package wrote it.
struct MeasurementView: View {
    let request: MeasurementArguments
    let selection: ModelArguments

    /// The engine belongs to the run. It is made once, when the view is first
    /// built, and nothing touches it until the run starts.
    @State private var engine = makeEngine()
    @State private var runner: MeasurementRun?
    @State private var stage = "not started"
    @State private var result: MeasurementResult?
    @State private var failure: Failure?

    var body: some View {
        NavigationStack {
            List {
                switch request {
                case .absent:
                    EmptyView()
                case .invalid(let reason):
                    Panel("Measurement", note: "The launch arguments were not understood, so nothing ran.") {
                        FailureLine(failure: .system(reason))
                    }
                case .plan(let plan):
                    Panel("Measurement", note: "Times are milliseconds since this process started.") {
                        SourcedRow(name: word("run"), value: plan.name, source: word("report and samples are named after it"))
                        SourcedRow(name: word("model"), value: selection.chosen?.displayName ?? "",
                                   source: selection.reason ?? "")
                        // The arm names stay as the engine spells them; the word
                        // between them is the app's, so it is its own key.
                        let order = plan.armOrder.map(\.name)
                        SourcedRow(name: word("first arm"), value: plan.firstArm.name,
                                   source: word("\(order[0]), then \(order[1]), then \(order[2])"))
                        SourcedRow(name: word("tokens per arm"), value: "\(plan.tokens)", source: word("the same prompt for every arm"))
                        SourcedRow(name: word("sample interval"), value: "\(plan.intervalMilliseconds) ms", source: word("footprint, external, pageins, disk bytes"))
                    }
                    FailureLine(failure: failure)
                    Panel("Stage") {
                        Text(stage).font(.footnote)
                    }
                    if let result {
                        Panel("Result") {
                            SourcedRow(name: word("status"), value: statusText(result.status), source: word("the last line of the report"))
                            SourcedRow(name: word("report"), value: result.reportURL.lastPathComponent, source: result.reportURL.path)
                            SourcedRow(name: word("samples"), value: result.samplesURL.lastPathComponent, source: result.samplesURL.path)
                        }
                    }
                }
            }
            .navigationTitle("Measure")
            .task { await start() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                runner?.note("lifecycle", "didEnterBackground")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                runner?.note("lifecycle", "willEnterForeground")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                runner?.note("lifecycle", "willResignActive")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                runner?.note("lifecycle", "didBecomeActive")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                runner?.note("lifecycle", "protectedDataWillBecomeUnavailable")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                runner?.note("lifecycle", "protectedDataDidBecomeAvailable")
            }
        }
    }

    private func statusText(_ status: MeasurementStatus) -> String {
        let text: String.LocalizationValue = switch status {
        case .done: "done"
        case .notPlaced: "not placed"
        case .failed: "failed"
        }
        return String(localized: text)
    }

    private func start() async {
        guard case .plan(let plan) = request, runner == nil else { return }
        guard let entry = selection.chosen else {
            failure = .system(selection.reason ?? "the launch named no model")
            return
        }
        guard entry == ModelManifest.miniCPM5_15B else {
            failure = .system("The reference token sequence requires MiniCPM5-15B.")
            return
        }
        let run = MeasurementRun(engine: engine, store: ModelStore(root: ModelStore.defaultRoot()),
                                 entry: entry, plan: plan,
                                 directory: MeasurementRun.defaultDirectory())
        runner = run
        // A locked screen suspends the process, and a suspended process stops
        // decoding: its times would be the lock's, not the engine's. The screen
        // stays awake for as long as the run does.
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
