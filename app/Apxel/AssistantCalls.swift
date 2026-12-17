import ApxelKit
import SwiftUI

enum OmniCallMode: String, Identifiable {
    case voice, video
    var id: String { rawValue }
}

struct AssistantCall: View {
    let model: ApxelModel
    let mode: OmniCallMode
    let memory: MemoryStore
    @State private var session = OmniSession()
    @State private var media = OmniMedia()

    var body: some View {
        OmniTalk(model: model, session: session, media: media, mode: mode, memory: memory)
            .interactiveDismissDisabled()
            .onDisappear { session.releaseModel(on: model.engine) }
    }
}

struct MemorySettings: View {
    let store: MemoryStore
    @State private var input = ""
    @State private var editing: UUID?
    @State private var confirm = false
    @State private var rejected = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    let status: String

    init(store: MemoryStore, initial: String, status: String) {
        self.status = status
        self.store = store
        _input = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Section {
                        Toggle("Use long-term memory", isOn: Binding(get: { store.enabled }, set: {
                            store.configure(enabled: $0, automatic: false)
                        }))
                        if store.enabled {
                            Toggle("Learn preferences during calls", isOn: Binding(get: { store.automatic }, set: {
                                store.configure(enabled: true, automatic: $0)
                            }))
                        }
                    } footer: {
                        Text("Chat and Omni calls match keywords and meaning on this device. Each reply can use up to three memories. Turning memory off pauses saving and recall.")
                    }
                    if store.enabled {
                        Section {
                            Toggle("Review conversations and tasks", isOn: Binding(get: { store.reflecting }, set: {
                                store.configure(enabled: true, automatic: store.automatic, reflection: $0)
                            }))
                            if store.reflecting && !status.isEmpty {
                                Text(status).font(.footnote).foregroundStyle(.secondary)
                            }
                        } footer: {
                            Text("Omni can extract preferences and project notes from Assistant chat and summarize task outcomes on device. Call review also requires call learning. Mail reviews use status only.")
                        }
                        Section {
                            TextField("I prefer short replies", text: $input, axis: .vertical)
                                .lineLimit(1...4).focused($focused).id("edit")
                            HStack {
                                Button(editing == nil ? word("Add memory") : word("Save changes")) {
                                    if store.save(input, replacing: editing) {
                                        reset()
                                    } else { rejected = true }
                                }.disabled(input.isEmpty).buttonStyle(.borderless)
                                Spacer()
                                if editing != nil { Button("Cancel") { reset() }.buttonStyle(.borderless) }
                            }
                            if rejected {
                                Text("Use a short preference without private codes or links. Limit 100 memories.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        } header: { Text("Personal preferences") } footer: {
                            Text("Say “Remember that I like tea” in a call, or type it in Assistant. Automatic learning lets Omni save short statements you make. Review mistakes here. Avoid sharing sensitive details.")
                        }
                    }
                    if store.failed { Text("Memory is unavailable. Check device storage and try again.").foregroundStyle(.red) }
                    Section {
                        ForEach(store.entries) { entry in
                            Button {
                                input = entry.text
                                editing = entry.id
                                proxy.scrollTo("edit")
                                focused = true
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(verbatim: entry.text).foregroundStyle(.primary)
                                        HStack {
                                            Text(entry.updated, format: .dateTime.year().month().day())
                                            if entry.source == .chat { Text("Assistant chat") }
                                            else if entry.source == .call { Text("Omni call") }
                                            else if entry.source == .manual { Text("Saved by you") }
                                        }.font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if store.enabled { Image(systemName: "pencil") }
                                }
                            }.disabled(!store.enabled)
                            .swipeActions {
                                Button("Delete", role: .destructive) {
                                    if editing == entry.id { reset() }
                                    store.remove(entry.id)
                                }
                            }
                        }
                    } header: { Text("Saved memories") }
                    if !store.summaries.isEmpty {
                        Section("Recent reviews") {
                            ForEach(store.summaries) { summary in
                                ReviewRow(store: store, summary: summary)
                                    .swipeActions {
                                        Button("Delete", role: .destructive) { store.removeSummary(summary.id) }
                                    }
                            }
                        }
                    }
                    Section {
                        if !store.entries.isEmpty || !store.summaries.isEmpty {
                            Button("Clear all memories", role: .destructive) { confirm = true }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .privacySensitive()
            .navigationTitle("Long-term memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Delete all saved memories?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Clear all memories", role: .destructive) { reset(); store.clear() }
            }
        }
    }

    private func reset() { rejected = false; editing = nil; input = ""; focused = false }
}

private struct ReviewRow: View {
    let store: MemoryStore
    let summary: MemorySummary
    @Environment(\.locale) private var locale

    private var title: String {
        switch summary.source {
        case .call: word("Call summary")
        case .task: word("Task outcome")
        default: word("Chat summary")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                Text(summary.updated, format: .dateTime.month().day().hour().minute())
            }.font(.caption).foregroundStyle(.secondary)
            ForEach(summary.lines.indices, id: \.self) { i in
                let line = summary.lines[i]
                if case .correction(let id, let text) = line,
                   let old = store.entries.first(where: { $0.id == id }) {
                    Label("Possible change", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange).font(.caption)
                    Text(verbatim: old.text).foregroundStyle(.secondary)
                    Text(verbatim: text)
                    HStack {
                        Button("Keep original") { store.keepOriginal(in: summary.id, line: line) }
                        Button("Replace previous memory") { _ = store.save(text, replacing: id) }
                    }.buttonStyle(.bordered).disabled(!store.enabled)
                } else if let text = store.text(for: line, chinese: locale.language.languageCode?.identifier == "zh") {
                    Text(verbatim: text)
                }
            }
        }.padding(.vertical, 4)
    }
}
