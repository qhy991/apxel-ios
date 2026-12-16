import ApxelKit
import SwiftUI

extension Color {
    static let apxel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.69, green: 0.61, blue: 1, alpha: 1)
            : UIColor(red: 0.30, green: 0.18, blue: 0.86, alpha: 1)
    })
}

/// A titled block. Every section on every screen is one of these, so the four
/// pages read the same way. Its title and note are the app's own words, so
/// they are localized.
struct Panel<Content: View>: View {
    let title: LocalizedStringResource?
    let note: LocalizedStringResource?
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringResource? = nil, note: LocalizedStringResource? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.system(.headline, design: .rounded))
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        // The secondary grouped background follows light and dark mode, and
        // the page's own background shows between cards.
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// One label, one value, and where the value came from.
struct SourcedRow: View {
    let name: String
    let value: String
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(name)
                Spacer(minLength: 12)
                Text(value).monospacedDigit().multilineTextAlignment(.trailing)
            }
            Text(source).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// A measured number with what it was measured over. The caption always says
/// how many samples there were.
struct MeasureRow: View {
    let name: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(name)
                Spacer(minLength: 12)
                Text(value).monospacedDigit().fontWeight(.semibold).multilineTextAlignment(.trailing)
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// min / median / max of a distribution, written out the way the brief asks
/// for: no average to flatten the worst case.
struct DistributionRows: View {
    let distribution: Distribution?
    let format: (Double) -> String

    var body: some View {
        if let distribution {
            MeasureRow(name: word("min"), value: format(distribution.minimum),
                       detail: word("of \(distribution.count) samples"))
            MeasureRow(name: word("median"), value: format(distribution.median),
                       detail: word("of \(distribution.count) samples"))
            MeasureRow(name: word("max"), value: format(distribution.maximum),
                       detail: word("of \(distribution.count) samples"))
        } else {
            Text("Not measured yet.").font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// What a screen says when no model is open: what to do about it, not a zero.
struct NeedsModel: View {
    let model: ApxelModel

    var body: some View {
        if !model.hasEngine {
            Label("This build links no engine, so nothing here can be measured. The phone build links it.",
                  systemImage: "iphone.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if !model.isPlaced {
            Label("No model is placed yet. Import one on the Deploy tab.", systemImage: "square.and.arrow.down")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if model.isOpening {
            HStack(spacing: 8) {
                ProgressView()
                Text("Opening the model. The first Metal pipeline takes a while.")
            }
            .font(.footnote)
        } else {
            Button("Open model") { Task { await model.openModel() } }
                .buttonStyle(.borderedProminent)
        }
    }
}

/// What a launch that named no model the app knows shows instead of the tabs:
/// there is no model for the screens to work on, so there is nothing to show.
struct LaunchProblem: View {
    let reason: String

    var body: some View {
        NavigationStack {
            List {
                Panel("Launch", note: "The launch arguments were not understood, so no model was built.") {
                    FailureLine(failure: .system(reason))
                }
            }
        }
    }
}

/// The engine's own readings of one WAV, as both speech pages show them: the
/// rate and the contract beside it, the audio, the levels, the synthesis time
/// and the bytes on disk.
struct SpeechRows: View {
    let speech: SpeechReport

    var body: some View {
        let peak = String(format: "%.4f", speech.peak)
        let share = speech.synthesizeSeconds / max(speech.seconds, 0.001)
        MeasureRow(name: word("sample rate"), value: "\(speech.sampleRateHz) Hz",
                   detail: word("the contract promises \(speech.contractSampleRateHz) Hz"))
        MeasureRow(name: word("samples"), value: "\(speech.samples)",
                   detail: word("\(Format.seconds(speech.seconds)) of audio, complete \(String(speech.complete))"))
        MeasureRow(name: word("rms"), value: String(format: "%.4f", speech.rms),
                   detail: word("peak \(peak); \(speech.outsideRange) samples outside [-1, 1]"))
        MeasureRow(name: word("synthesize"), value: Format.seconds(speech.synthesizeSeconds),
                   detail: word("\(Format.percent(share)) of the audio's length"))
        MeasureRow(name: word("wav"), value: Format.bytes(Int64(speech.wavBytes)) + " B",
                   detail: word("what the engine wrote"))
    }
}

/// How a run ended, in the device's language: the report's last line says which
/// of the three it was, and the reason for a run that did not finish is the
/// engine's own sentence, shown as it wrote it.
func speechStatusText(_ status: SpeechStatus) -> String {
    let text: String.LocalizationValue = switch status {
    case .done: "done"
    case .notPlaced: "not placed"
    case .failed: "failed"
    }
    return String(localized: text)
}

/// The engine's own readings of one transcription, as both transcribe pages show
/// them: the language the request asked in, the rate it accepted with the
/// contract, the audio it read, the decode, and the transcript's bytes.
struct TranscriptionRows: View {
    let report: TranscriptionReport

    var body: some View {
        MeasureRow(name: word("language"), value: report.language,
                   detail: word("the language the request asked in; auto asks the family to detect the spoken language"))
        MeasureRow(name: word("sample rate"), value: "\(report.sampleRateHz) Hz",
                   detail: word("the contract promises \(report.contractSampleRateHz) Hz, \(report.channels) channel(s)"))
        MeasureRow(name: word("audio"), value: "\(report.samples)",
                   detail: word("\(Format.seconds(report.seconds)) of audio, rms \(String(format: "%.4f", report.rms))"))
        MeasureRow(name: word("transcribe"), value: Format.seconds(report.transcribeSeconds),
                   detail: word("\(report.tokens) tokens, \(String(format: "%.2f", report.tokensPerSecond)) tokens/s, \(Format.percent(report.realtimeFactor)) of realtime, complete \(String(report.complete))"))
        MeasureRow(name: word("transcript"), value: Format.bytes(Int64(report.transcriptBytes)) + " B",
                   detail: word("what the engine wrote"))
    }
}

/// How a transcription run ended: the report's last line says which of the three
/// it was, and the reason for a run that did not finish is the engine's own
/// sentence, shown as it wrote it.
func transcriptionStatusText(_ status: TranscriptionStatus) -> String {
    let text: String.LocalizationValue = switch status {
    case .done: "done"
    case .notPlaced: "not placed"
    case .failed: "failed"
    }
    return String(localized: text)
}

/// What a transcription run is doing, in the device's language.
///
/// The run reports its stages as log text, which is English the way its report
/// and its log are, so the page puts its own sentence to the stages it knows. A
/// stage this page has no sentence for is shown as the package wrote it, which
/// is what a line of log text is.
func transcriptionStageText(_ stage: String) -> String {
    let text: String.LocalizationValue? = switch stage {
    case "not started": "not started"
    case "starting": "starting"
    case "checking the placed model": "checking the placed model"
    case "resampling the audio": "resampling the audio"
    case "transcribing": "transcribing"
    case "done": "done"
    default: nil
    }
    return text.map { String(localized: $0) } ?? stage
}

/// What a run is doing, in the device's language.
///
/// The run reports its stages as log text, which is English the way its report
/// and its log are, so the page puts its own sentence to the stages it knows. A
/// stage this page has no sentence for is shown as the package wrote it, which
/// is what a line of log text is.
func speechStageText(_ stage: String) -> String {
    let text: String.LocalizationValue? = switch stage {
    case "not started": "not started"
    case "starting": "starting"
    case "checking the placed model": "checking the placed model"
    case "speaking": "speaking"
    case "done": "done"
    default: nil
    }
    return text.map { String(localized: $0) } ?? stage
}

/// The failure of the last thing that was asked for, in the engine's words.
struct FailureLine: View {
    let failure: Failure?

    var body: some View {
        if let failure {
            Label(describe(failure), systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.red)
                // A page that starts with this line has no card around it to
                // align it; without this it sits in the middle of the page.
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
