import ApxelKit
import SwiftUI
import os

struct ClassificationView: View {
    let model: ApxelModel
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var labels = ""
    @State private var running = false
    @State private var scores: [Float] = []
    @State private var problem: String?

    private var request: Classification? {
        Classification(entry: model.entry, text: input, labels: labels)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Text to classify") {
                    TextField("Enter up to 1,000 characters", text: $input, axis: .vertical)
                        .lineLimit(3...8)
                    Button("Try an example") {
                        input = word("I loved this book.")
                        labels = word("Positive") + "\n" + word("Negative")
                    }
                }
                Section("Labels") {
                    TextField("One label per line", text: $labels, axis: .vertical)
                        .lineLimit(2...8)
                    Text("Use 2–8 different labels, up to 60 characters each.").font(.footnote).foregroundStyle(.secondary)
                }
                if let request, scores.count == request.labels.count {
                    Section("Scores") {
                        ForEach(scores.indices.sorted { scores[$0] > scores[$1] }, id: \.self) { i in
                            LabeledContent(request.labels[i], value: Double(scores[i]), format: .percent.precision(.fractionLength(1)))
                            ProgressView(value: scores[i])
                        }
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                Button {
                    if let request { Task { await classify(request) } }
                } label: {
                    if running { ProgressView() } else { Label("Classify text", systemImage: "tag") }
                }
                .disabled(request == nil)
            }
            .disabled(running)
            .onChange(of: [input, labels]) { scores = []; problem = nil }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(model.entry.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(running) }
            .interactiveDismissDisabled(running)
        }
    }

    private func classify(_ request: Classification) async {
        guard !running else { return }
        problem = nil
        scores = []
        let free = os_proc_available_memory()
        if free > 0, free < model.entry.totalBytes + (512 << 20) {
            problem = word("Insufficient memory. Close other models or try d3-lite.")
            return
        }
        running = true
        defer { running = false }
        do {
            scores = try await model.engine.classify(json: request.json, count: request.labels.count,
                                                     model: model.store.home(model.entry))
        } catch {
            problem = Failure(error).message
        }
    }
}
