import ApxelKit
import SwiftUI
import UniformTypeIdentifiers

struct DeployView: View {
    let model: ApxelModel
    let models: [ApxelModel]
    let active: ApxelModel?
    @Binding var showing: String
    let about: (() -> Void)?
    let useModel: () -> Void

    @State private var confirmDownload = false
    @State private var confirmRemoval = false
    @State private var confirmDiscard = false
    @AppStorage("downloadProvider") private var provider: DownloadProvider = .modelScope
    @State private var cellular = false
    @State private var selectedChat: String?
    @State private var picking = false
    @State private var folder = false
    @State private var address = ""
    @FocusState private var enteringURL: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Picker("Model", selection: Binding(get: { model.entry.purpose }, set: { next in
                        if next == .chat {
                            showing = selectedChat ?? active?.entry.id ?? ModelManifest.qwen3_06B.id
                        } else if let entry = ModelManifest.defaultEntry(for: next) {
                            showing = entry.id
                        }
                    })) {
                        Text("Chat").tag(ModelEntry.Purpose.chat)
                        Text(verbatim: "Omni").tag(ModelEntry.Purpose.omni)
                        Text("Speak").tag(ModelEntry.Purpose.speech)
                        Text("Transcribe").tag(ModelEntry.Purpose.transcription)
                        Text("Classify").tag(ModelEntry.Purpose.classification)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.busy || picking)
                    summary
                    if model.entry.purpose == .omni {
                        Panel("One model, three inputs") {
                            Label("Ask about a photo or a short recording, or type a question. Omni replies in text.", systemImage: "photo.on.rectangle")
                                .font(.subheadline)
                            Text("Q4_K_M · 384 × 384 · Up to 30 seconds of audio")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if model.entry == ModelManifest.clef {
                        Label("Experimental. Requires more than 6 GB of available app memory.", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    FailureLine(failure: model.failure)
                    status
                    if [.chat, .classification].contains(model.entry.purpose) { catalog }
                    if model.isPlaced {
                        if model.entry.purpose == .chat, model.ledger != nil { placement }
                        Panel {
                            DisclosureGroup("Replace model files") { importPaths.padding(.top, 10) }
                                .disabled(model.busy)
                        }
                    } else if !model.busy {
                        Panel {
                            DisclosureGroup("Other import options") { importPaths.padding(.top, 10) }
                                .disabled(model.partialBytes > 0)
                        }
                    }
                    manifest
                    if model.isPlaced {
                        Button("Remove local model", role: .destructive) { confirmRemoval = true }
                            .disabled(models.contains { $0.busy })
                            .frame(minHeight: 44)
                            .confirmationDialog("Remove these files and clear this model’s conversation?",
                                                isPresented: $confirmRemoval, titleVisibility: .visible) {
                                Button("Remove local model", role: .destructive) { model.removeLocalModel() }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("On-device models")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let about { Button(action: about) { Label("About", systemImage: "info.circle") } }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: folder ? [.folder] : [.data],
                          allowsMultipleSelection: !folder) { result in
                switch result {
                case .success(let urls):
                    if folder, let source = urls.first {
                        Task { await model.importPickedFolder(source) }
                    } else {
                        Task { await model.importPickedFiles(urls) }
                    }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled {
                        model.reportFailure(error.localizedDescription)
                    }
                }
            }
            .sheet(isPresented: $confirmDownload) {
                downloadSheet.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            }
            .confirmationDialog("Remove the partial download?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Remove download", role: .destructive) { model.discardDownload() }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: showing) {
                if model.entry.purpose == .chat { selectedChat = showing }
                address = ""
                enteringURL = false
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var catalog: some View {
        Panel(model.entry.purpose == .chat ? "Chat models" : "Classification models") {
            ForEach(models.filter { $0.entry.purpose == model.entry.purpose }.sorted { $0.entry.totalBytes < $1.entry.totalBytes },
                    id: \.entry.id) { item in
                let selected = item.entry.id == showing
                Button {
                    if item.entry.purpose == .chat { selectedChat = item.entry.id }
                    showing = item.entry.id
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(selected ? Color.apxel : Color.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.entry.displayName).font(.subheadline.weight(.semibold))
                            HStack(spacing: 6) {
                                Text(size(item.entry.totalBytes))
                                if item.isPlaced {
                                    Text("On device").foregroundStyle(Color.apxel)
                                } else if item.downloading {
                                    Text("Downloading")
                                } else if item.partialBytes > 0 {
                                    Text("Paused")
                                } else if item.entry == ModelManifest.qwen3_06B {
                                    Text("Good first model")
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: item.isPlaced ? "checkmark.seal.fill" : "arrow.down.circle")
                            .foregroundStyle(item.isPlaced ? Color.green : Color.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 9)
                    .background(selected ? Color.apxel.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(model.busy || picking)
            }
        }
    }

    private var downloadSheet: some View {
        let singleSource = model.entry == ModelManifest.botPsy
        let source: DownloadProvider = singleSource ? .huggingFace : provider
        return NavigationStack {
            Form {
                Section {
                    LabeledContent(model.entry.displayName, value: size(model.entry.totalBytes))
                    if singleSource {
                        LabeledContent("Download source", value: source.rawValue)
                        Text("BF16 download. Quantized to 4-bit on device when opened. Choose the planner in Assistant.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Picker("Download source", selection: $provider) {
                            ForEach(DownloadProvider.allCases, id: \.self) { option in
                                Text(verbatim: option.rawValue).tag(option)
                            }
                        }
                    }
                    if let repo = model.entry.repository(provider: source) {
                        Link(destination: repo.page) {
                            Label("Model card and license", systemImage: "arrow.up.right.square")
                        }
                    }
                    Toggle("Allow cellular data", isOn: $cellular)
                } footer: {
                    Text("Keep the app open. You can pause and resume the download. Each file is checked with SHA-256 before use.")
                }
                Button {
                    confirmDownload = false
                    model.download(cellular: cellular, provider: source)
                } label: {
                    Text("Download").frame(maxWidth: .infinity).font(.headline)
                }
            }
            .navigationTitle("Download model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { confirmDownload = false }
                }
            }
        }
    }

    private var icon: String {
        switch model.entry.purpose {
        case .omni: "waveform.and.magnifyingglass"
        case .chat: "bubble.left.and.bubble.right.fill"
        case .speech: "waveform"
        case .transcription: "text.bubble.fill"
        case .classification: "tag.fill"
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: icon)
                    .font(.title2)
                    .frame(width: 46, height: 46)
                    .background(.white.opacity(0.17), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityHidden(true)
                Spacer()
                if model.isPlaced {
                    Label("Verified", systemImage: "checkmark.seal.fill")
                } else if model.busy {
                    ProgressView().tint(.white)
                } else {
                    if model.partialBytes > 0 {
                        Label("Paused", systemImage: "pause.circle")
                    } else {
                        Label("Not imported", systemImage: "arrow.down.circle")
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            VStack(alignment: .leading, spacing: 5) {
                Text(model.entry.displayName)
                    .font(.system(.title2, design: .rounded, weight: .bold))
                Text("\(model.entry.files.count) files · \(size(model.entry.totalBytes))")
                    .font(.subheadline).monospacedDigit()
            }
            if model.isPlaced {
                Button(action: useModel) {
                    HStack {
                        switch model.entry.purpose {
                        case .omni: Text("Open Omni")
                        case .chat: Text("Start chat")
                        case .speech: Text("Open speech synthesis")
                        case .transcription: Text("Open transcription")
                        case .classification: Text("Classify text")
                        }
                        Spacer()
                        Image(systemName: "arrow.right")
                    }
                    .font(.headline)
                    .foregroundStyle(Color.indigo)
                    .padding(.horizontal)
                    .frame(minHeight: 46)
                    .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled([.chat, .classification, .omni].contains(model.entry.purpose) && active?.busy == true)
            } else if model.downloading || model.partialBytes > 0 {
                let bytes = transferred
                ProgressView(value: Double(bytes), total: Double(model.entry.totalBytes)).tint(.white)
                HStack {
                    if bytes < model.entry.totalBytes && size(bytes) == size(model.entry.totalBytes) {
                        Text("\(size(model.entry.totalBytes - bytes)) remaining").monospacedDigit()
                    } else {
                        Text("\(size(bytes)) of \(size(model.entry.totalBytes))").monospacedDigit()
                    }
                    Spacer()
                    if model.downloading {
                        Button("Pause") { model.pauseDownload() }.tint(.white).buttonStyle(.bordered)
                    } else {
                        Button { confirmDiscard = true } label: {
                            Label("Remove download", systemImage: "trash").labelStyle(.iconOnly)
                        }.tint(.white).frame(minWidth: 44, minHeight: 44)
                        Button("Resume") { promptDownload() }.tint(.white).buttonStyle(.bordered)
                    }
                }
                .font(.subheadline)
            } else if !model.busy {
                Button(action: promptDownload) {
                    Label("Download model", systemImage: "arrow.down.to.line")
                        .font(.headline).foregroundStyle(Color.indigo)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(red: 0.17, green: 0.11, blue: 0.48),
                                    Color(red: 0.36, green: 0.21, blue: 0.88)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(alignment: .trailing) {
                    ZStack {
                        ForEach(1...8, id: \.self) { index in
                            Circle().stroke(.white.opacity(0.12), lineWidth: 1)
                                .frame(width: CGFloat(index * 31))
                        }
                    }
                    .offset(x: 98, y: 22)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func promptDownload() {
        cellular = false
        confirmDownload = true
    }

    private var transferred: Int64 {
        guard let progress = model.progress else { return model.partialBytes }
        let files = model.entry.files.sorted { $0.bytes < $1.bytes }
        let completed = files.prefix { $0.path != progress.path }.reduce(Int64(0)) { $0 + $1.bytes }
        let current = progress.phase == .verifying ? progress.total : progress.bytesDone
        return max(model.partialBytes, completed + current)
    }

    private var manifest: some View {
        Panel("Model files") {
            let receipt = model.receipt
            if let receipt {
                Text("verified \(receipt.verifiedAt)").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.entry.files) { file in
                Divider()
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(Format.bytes(file.bytes) + " B").monospacedDigit()
                        Text("SHA-256 " + file.sha256).monospaced().textSelection(.enabled)
                        if let verified = receipt?.files.first(where: { $0.path == file.path }) {
                            Text("\(Format.bytes(verified.bytes)) B hashed in \(Format.ms(verified.seconds * 1000))")
                            Text(verified.sha256).monospaced().textSelection(.enabled)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: file.role == .weights ? "cpu" : "doc.text")
                            .foregroundStyle(Color.apxel)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.path).font(.subheadline).foregroundStyle(Color.primary)
                            Text(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
                                .font(.caption).foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private var importPaths: some View {
        VStack(spacing: 12) {
            Button {
                folder = true
                picking = true
            } label: {
                Label("Choose model folder", systemImage: "folder")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy)
            if !model.entry.files.contains(where: { $0.path.contains("/") }) {
                Button {
                    folder = false
                    picking = true
                } label: {
                    Label("Choose files", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
            }
            Divider()
            DisclosureGroup("Download from URL") {
                VStack(alignment: .leading) {
                    TextField("http://192.168.1.10:8000/", text: $address)
                        .focused($enteringURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                    Text("The address is a folder that serves \(model.entry.files.map(\.path).joined(separator: ", ")).")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Download") {
                        enteringURL = false
                        let url = address
                        Task { await model.importFromURL(url) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.busy || address.isEmpty)
                }
                .padding(.top, 10)
            }
            .frame(minHeight: 38)
        }
    }

    @ViewBuilder private var status: some View {
        if let progress = model.progress {
            Panel("Status", note: phaseNote(progress.phase)) {
                if let source = model.downloadProvider {
                    LabeledContent("Download source", value: source.rawValue).font(.subheadline)
                }
                Text(progress.path).font(.footnote)
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                    Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)).monospacedDigit()
                } else {
                    ProgressView()
                }
                Text("\(Format.bytes(progress.bytesDone)) B of \(Format.bytes(progress.total)) B")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        } else if case .refused(let checks) = model.deployment {
            Panel("Status", note: "Nothing was placed. The files are gone from staging.") {
                ForEach(checks) { checkLine($0) }
            }

        }
    }

    private func phaseNote(_ phase: ImportProgress.Phase) -> LocalizedStringResource {
        switch phase {
        case .copying: return model.downloading ? "Downloading" : "Copying"
        case .verifying: return "Verifying sha256 of the file"
        }
    }

    private func checkLine(_ check: FileCheck) -> some View {
        Label(describe(check.report), systemImage: check.report.verdict == .matches
            ? "checkmark.circle" : "xmark.circle")
            .font(.footnote)
            .foregroundStyle(check.report.verdict == .matches ? .green : .red)
    }

    @ViewBuilder private var placement: some View {
        Panel("Placement ledger",
              note: "How much of the model the engine mapped, how much it copied, and what the process is charged for.") {
            if let ledger = model.ledger {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(ledger.rows) { row in
                        SourcedRow(name: describe(row),
                                   value: row.value.source.isMeasured ? Format.gib(row.value.bytes) : word("not measured"),
                                   source: describe(row.value.source))
                    }
                    if let pageIns = ledger.pageIns {
                        SourcedRow(name: word("pageins"), value: Format.bytes(pageIns.bytes),
                                   source: describe(pageIns.source))
                    }
                    if let ratio = ledger.footprintOfMapped {
                        MeasureRow(name: word("footprint of mapped"),
                                   value: Format.percent(ratio),
                                   detail: word("phys_footprint over the loader's mapped bytes"))
                    }
                    if ledger.loaderSaysNothingCopied {
                        Label("The loader reports 0 bytes copied.", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(.green)
                    }
                    if let line = ledger.mappingLine {
                        Text(line).font(.caption2).monospaced().foregroundStyle(.secondary)
                    }
                    if let info = model.openInfo {
                        SourcedRow(name: word("open time"),
                                   value: Format.seconds(info.tokenizerSeconds + info.loadSeconds),
                                   source: word("tokenizer \(Format.seconds(info.tokenizerSeconds)), load \(Format.seconds(info.loadSeconds)), from apx_chat_open_timed"))
                    }
                }
            }
        }
    }
}
