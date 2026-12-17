import ApxelKit
import SwiftUI

extension InboxError {
    var explanation: String {
        switch self {
        case .invalidAccount: word("Enter a personal @163.com address and a client authorization code.")
        case .authorization: word("Sign-in failed. Check the 163 address and client code, then reconnect.")
        case .access: word("163 refused inbox access. Check IMAP and account security on the 163 website.")
        case .connection: word("Could not connect to 163 over TLS. Check the network and try again.")
        case .mailboxState: word("163 did not return the inbox status. Please refresh.")
        case .malformed: word("A mail response from 163 could not be parsed.")
        case .tooLarge: word("The response from 163 exceeded the size limit.")
        case .changed: word("The mailbox changed. Refresh the inbox.")
        case .keychain: word("Could not access the device Keychain. Unlock the phone and retry.")
        }
    }
}

@MainActor @Observable
final class InboxStore {
    private(set) var address = ""
    private(set) var messages: [InboxMessage] = []
    private(set) var updated: Date?
    private(set) var busy = false
    private(set) var error: InboxError?
    private var refreshTask: Task<Void, Never>?
    private let linked = "mail.163.linked"

    var unread: Int { messages.filter(\.unread).count }

    func activate() {
        guard !busy, UserDefaults.standard.bool(forKey: linked), error != .authorization,
              updated.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        refresh()
    }

    func refresh(with new: NetEaseAccount? = nil) {
        guard !busy else { return }
        busy = true
        error = nil
        refreshTask = Task {
            defer { busy = false; refreshTask = nil }
            do {
                guard let account = try new ?? NetEaseAccount.stored() else {
                    UserDefaults.standard.removeObject(forKey: linked)
                    return
                }
                if new == nil { address = account.address }
                let items = try await account.inbox()
                try Task.checkCancellation()
                if new != nil {
                    try account.remember()
                    if account.address != address { AgentAlerts.shared.setMail(false) }
                    UserDefaults.standard.set(true, forKey: linked)
                }
                address = account.address
                messages = items
                if AgentAlerts.shared.mail { AgentAlerts.shared.withdrawRead(items) }
                updated = Date()
            } catch {
                if !Task.isCancelled { self.error = error as? InboxError ?? .connection }
            }
        }
    }

    func waitForRefresh() async { await refreshTask?.value }
    func cancel() { refreshTask?.cancel() }

    func disconnect() {
        guard !busy else { return }
        do {
            try NetEaseAccount.forget()
            AgentAlerts.shared.setMail(false)
            UserDefaults.standard.removeObject(forKey: linked)
            address = ""
            messages = []
            updated = nil
            error = nil
        } catch { self.error = .keychain }
    }
}

struct InboxCard: View {
    let store: InboxStore
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: "tray.fill").font(.title2).foregroundStyle(.blue)
                    .frame(width: 44, height: 44).background(.blue.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text("163 Inbox").font(.headline)
                    Group {
                        if store.busy { Text("Checking inbox…") }
                        else if store.error != nil { Text("Check connection") }
                        else if store.address.isEmpty { Text("Connect for read-only mail and local summaries") }
                        else { Text("\(store.unread) unread in the latest \(store.messages.count)") }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
            }.padding(14).contentShape(Rectangle()).multilineTextAlignment(.leading)
        }.buttonStyle(.plain)
    }
}

struct InboxView: View {
    let store: InboxStore
    let scheduler: AssistantScheduler
    let session: AssistantSession
    let request: InboxRequest
    private struct Snapshot: Identifiable {
        let id = UUID()
        let address: String
        let messages: [InboxMessage]
    }
    @State private var snapshot: Snapshot?
    @State private var source: InboxMessage?
    @State private var autoOpen: Bool
    @State private var address = ""
    @State private var code = ""
    @State private var invalid = false
    @State private var unread = false
    @State private var today = false
    @State private var search = ""
    @State private var selected: InboxMessage?
    @State private var confirming = false
    @FocusState private var enteringAccount: Bool
    @Environment(\.scenePhase) private var phase

    init(store: InboxStore, scheduler: AssistantScheduler, session: AssistantSession, request: InboxRequest) {
        self.store = store
        self.scheduler = scheduler
        self.session = session
        self.request = request
        _autoOpen = State(initialValue: request.followUp)
        _unread = State(initialValue: request.unread)
        _today = State(initialValue: request.today)
    }

    var body: some View {
        Panel("163 Inbox") {
            if store.address.isEmpty { setup } else { connected }
            if store.busy {
                HStack {
                    ProgressView("Checking inbox…")
                    Spacer()
                    Button("Cancel") { store.cancel() }
                }
            }
            if let error = invalid ? InboxError.invalidAccount : store.error {
                Text(error.explanation).font(.footnote).foregroundStyle(.orange)
            }
        }
        if !store.address.isEmpty {
            if !messages.isEmpty {
                LocalMailAnalysis(scheduler: scheduler, prompt: InboxRequest.digest(messages, chinese: useChinese),
                                  heading: "Summarize subjects", automatic: !request.followUp && request.summarize && !store.busy && search.isEmpty)
                    .id(messages.map(\.id))
            }
            Panel {
                if messages.isEmpty && !store.busy { Text("No matching messages in this snapshot.") }
                ForEach(messages) { item in
                    Button { selected = item } label: {
                        HStack(alignment: .top) {
                            Circle().fill(item.unread ? Color.blue : .clear).frame(width: 8, height: 8).padding(.top, 6)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.subject.isEmpty ? word("No subject") : item.subject)
                                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(item.sender).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                if let date = item.date {
                                    Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if item.id != messages.last?.id { Divider() }
                }
            }.privacySensitive()
        }
        Color.clear.frame(height: 0)
            .onChange(of: phase) { if phase == .background { code = ""; selected = nil; source = nil } }
            .onChange(of: store.busy, initial: true) {
                guard autoOpen, !store.busy, !store.address.isEmpty, store.error == nil else { return }
                autoOpen = false
                if !messages.isEmpty { snapshot = Snapshot(address: store.address, messages: messages) }
            }
            .sheet(item: $snapshot, onDismiss: { source = nil }) { current in
                NavigationStack {
                    MailTasksView(session: session, scheduler: scheduler, request: request,
                                  messages: current.messages, open: { source = $0 }) {
                        guard let account = try NetEaseAccount.stored(), account.address == current.address else {
                            throw InboxError.changed
                        }
                        return try await account.taskPreviews(current.messages)
                    }
                    .navigationTitle("Mail follow-up").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { snapshot = nil } label: { Label("Back to inbox", systemImage: "xmark") }
                                .disabled(session.running)
                        }
                    }
                    .sheet(item: $source) { message in
                        InboxDetail(message: message, scheduler: scheduler)
                    }
                }
                .interactiveDismissDisabled(session.running)
            }
            .onDisappear { code = ""; if store.address.isEmpty { store.cancel() } }
            .sheet(item: $selected) { message in
                InboxDetail(message: message, scheduler: scheduler)
            }
            .confirmationDialog("Disconnect 163 on this iPhone?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) {
                    store.disconnect()
                    search = ""
                    address = ""
                    code = ""
                }
            } message: {
                Text("This removes the saved code and local list. Revoke the code separately on the 163 website.")
            }
    }

    private var messages: [InboxMessage] {
        store.messages.filter { item in
            (!unread || item.unread) && (!today || item.date.map(Calendar.current.isDateInToday) == true)
                && (search.isEmpty || item.subject.localizedCaseInsensitiveContains(search)
                    || item.sender.localizedCaseInsensitiveContains(search))
        }
    }

    private var setup: some View {
        Group {
            Text("Use Settings → POP3/SMTP/IMAP on 163 webmail to enable IMAP and create a client code. Never enter your mailbox password here.")
                .font(.subheadline)
            Link("Open 163 webmail", destination: URL(string: "https://mail.163.com/")!)
            TextField("Your @163.com address", text: $address)
                .focused($enteringAccount)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                .textFieldStyle(.roundedBorder).disabled(store.busy).accessibilityIdentifier("163.address")
            SecureField("Client authorization code", text: $code)
                .focused($enteringAccount)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textFieldStyle(.roundedBorder).disabled(store.busy).accessibilityIdentifier("163.code")
            Text("Apxel connects directly to 163 over TLS. It saves the code in this iPhone’s Keychain after verification. The code may allow more access than Apxel uses.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("Refreshes up to 20 recent headers on activation. Opening a message loads a text preview. No sending, deleting or marking as read.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Connect 163") {
                enteringAccount = false
                invalid = false
                do {
                    let account = try NetEaseAccount(address: address, code: code)
                    code = ""
                    store.refresh(with: account)
                } catch { invalid = true }
            }.buttonStyle(.borderedProminent).disabled(store.busy || code.isEmpty || address.isEmpty)
        }
    }

    private var connected: some View {
        Group {
            HStack {
                Text(store.address).lineLimit(1).privacySensitive()
                Spacer()
                Button("Disconnect", role: .destructive) { confirming = true }.disabled(store.busy)
            }.font(.subheadline)
            HStack {
                if let updated = store.updated {
                    Text(updated.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") { store.refresh() }.disabled(store.busy)
            }
            Text("Latest 20 · Read only · Filters apply to this list").font(.footnote).foregroundStyle(.secondary)
            TextField("Filter sender or subject", text: $search).textFieldStyle(.roundedBorder)
            HStack {
                Toggle("Unread", isOn: $unread)
                Toggle("Today", isOn: $today)
            }.toggleStyle(.button)
            Button { snapshot = Snapshot(address: store.address, messages: messages) } label: {
                Label("Find tasks in filtered mail", systemImage: "checklist")
            }.disabled(messages.isEmpty || store.busy || scheduler.work != nil || store.error != nil)
        }
    }
}

private var useChinese: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true }

struct InboxDetail: View {
    let message: InboxMessage
    let scheduler: AssistantScheduler
    @State private var preview: MailPreview?
    @State private var problem: InboxError?
    @State private var replying = false
    @State private var writing = false
    @State private var job: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(message.subject).font(.title3.bold())
                    Text(message.sender).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Draft to sender") { replying = true }.buttonStyle(.bordered)
                        .disabled(scheduler.work != nil)
                    if let preview {
                        if preview.text.isEmpty { Text("No supported text found. Open the original in Mail.") }
                        else {
                            LocalMailAnalysis(scheduler: scheduler, prompt: preview.analysisPrompt(chinese: useChinese),
                                              heading: "Analyze on device", automatic: false)
                            Divider()
                            if preview.partial { Text("Partial message · Quotes or later content may be omitted.").font(.caption) }
                            Text(verbatim: preview.text).textSelection(.enabled)
                        }
                    } else if let problem { Text(problem.explanation) }
                    else { ProgressView("Loading preview…") }
                }.frame(maxWidth: .infinity, alignment: .leading).padding()
            }.privacySensitive()
            .navigationTitle("Message preview").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .navigationDestination(isPresented: $replying) {
                ScrollView {
                    AssistantMail(draft: .reply(to: message), scheduler: scheduler, meeting: nil,
                                  inviting: false, writing: $writing, job: $job).padding()
                }
                .onDisappear { job?.cancel(); if writing { scheduler.cancel() } }
            }
            .task {
                do {
                    guard let account = try NetEaseAccount.stored() else { throw InboxError.keychain }
                    preview = try await account.preview(message)
                } catch { problem = error as? InboxError ?? .connection }
            }
        }
    }
}

private struct LocalMailAnalysis: View {
    let scheduler: AssistantScheduler
    let prompt: String
    let heading: LocalizedStringKey
    let automatic: Bool
    @State private var answer = ""
    @State private var run = false
    @State private var attempted = false

    var body: some View {
        Panel {
            if let model = scheduler.selected(for: .mail) {
                HStack {
                    Button { run.toggle() } label: {
                        Label(heading, systemImage: "sparkles")
                    }.disabled(run || scheduler.work != nil)
                    Spacer()
                    if run { ProgressView() }
                }
                Text(model.displayName).font(.caption).foregroundStyle(.secondary)
                if run, let stream = scheduler.current?.streamingText, scheduler.work == .mail {
                    MarkdownReply(stream).equatable()
                } else if !answer.isEmpty {
                    MarkdownReply(answer).equatable()
                }
                Text("AI uses a short excerpt. Verify dates and requests in the original email.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Install a chat model in Deploy to analyze mail on this device.").font(.footnote)
            }
        }
        .onChange(of: automatic, initial: true) {
            if automatic && !attempted && scheduler.selected(for: .mail) != nil { run = true }
        }
        .task(id: run) {
            guard run else { return }
            attempted = true
            defer { run = false }
            do {
                answer = try await scheduler.generate(prompt, for: .mail)
            } catch {
                if !Task.isCancelled { answer = word("Analysis unavailable. Try again.") }
            }
        }
        .onDisappear { if run && scheduler.work == .mail { scheduler.cancel() } }
    }
}
