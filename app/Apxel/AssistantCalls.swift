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

    init(store: MemoryStore, initial: String) {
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
                        Text("On this device only. Assistant chat and Omni calls can use up to three saved preferences per reply. Turning memory off pauses saving and recall.")
                    }
                    if store.enabled {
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
                                        Text(entry.updated, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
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
                        if !store.entries.isEmpty {
                            Button("Clear all memories", role: .destructive) { confirm = true }
                        }
                    } header: { Text("Saved memories") }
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
