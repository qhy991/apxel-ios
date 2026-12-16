import ApxelKit
import SwiftUI

struct MailTasksView: View {
    let session: AssistantSession
    let scheduler: AssistantScheduler
    let request: InboxRequest
    let messages: [InboxMessage]
    let open: (InboxMessage) -> Void
    let fetch: () async throws -> [String: MailPreview]

    @State private var list: MailTaskList?
    @State private var selected = Set<Int>()
    @State private var titles: [Int: String] = [:]
    @State private var modelName: String?
    @State private var incomplete = false
    @State private var more = false
    @State private var window: MailTimeWindow?
    @State private var slots: [Date] = []
    @State private var start: Date?
    @State private var manual = Date(timeIntervalSinceNow: 3600)
    @State private var failure: String?
    @State private var needsSettings = false
    @State private var loading = false
    @State private var analyzing = false
    @State private var job: Task<Void, Never>?
    @State private var saved: MailReminderBatch?
    @State private var confirming = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if saved == nil {
                    Label("Read-only · Latest 20 · Short text previews", systemImage: "lock.shield")
                        .foregroundStyle(.secondary).font(.footnote)
                }
                content
            }.padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if let list, !list.lines.isEmpty && !loading && saved == nil {
                savePanel(list)
            }
        }
        .privacySensitive()
        .onAppear { if list == nil && job == nil { load() } }
        .onDisappear { stop() }
        .onChange(of: phase) {
            if phase == .background {
                confirming = false
                stop()
            }
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            if let saved {
                Panel {
                    Label("Reminders saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.headline)
                    if let time = saved.reminders.first?.start {
                        Text(time.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                    }
                    ForEach(saved.reminders) { Text(verbatim: $0.title) }
                }
            } else {
                if loading {
                    Panel {
                        HStack {
                            ProgressView()
                            Text(analyzing ? word("Finding tasks on device…") :
                                 list == nil ? word("Loading mail previews…") : word("Checking availability…"))
                                .font(.subheadline)
                            Spacer()
                            Button("Cancel") { stop() }
                        }
                    }
                }
                if let failure {
                    Panel {
                        Text(failure).foregroundStyle(.orange).font(.subheadline)
                        if needsSettings {
                            Button("Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                        }
                    }
                }
                if let list {
                    tasks(list)
                    if !list.lines.isEmpty && !loading {
                        timing
                    }
                } else if !loading {
                    Button("Retry") { load() }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func tasks(_ list: MailTaskList) -> some View {
        Panel {
            HStack {
                Label("Review tasks", systemImage: "checklist").font(.headline)
                Spacer()
                Text("\(selected.count) selected").font(.subheadline).foregroundStyle(Color.apxel)
            }
            if let modelName { Text(verbatim: modelName).font(.caption).foregroundStyle(.secondary) }
            Text("Reviewed \(list.count) messages · \(list.incomplete) with limited text")
                .font(.caption).foregroundStyle(.secondary)
            if !selected.isEmpty {
                Text("Check selected tasks against the original messages before saving.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if incomplete {
                Text("Automatic selection unavailable for some text. Select the lines you want.")
                    .font(.footnote).foregroundStyle(.orange)
            } else if selected.isEmpty && !loading {
                Text("No tasks selected. Check the excerpts below.").font(.footnote)
            }
            ForEach(list.lines.filter { selected.contains($0.id) }) { row in
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .top) {
                        Button { selected.remove(row.id) } label: {
                            Image(systemName: "checkmark.circle.fill").font(.title2)
                        }.accessibilityLabel("Remove from selection")
                        TextField("Reminder title", text: Binding(
                            get: { titles[row.id] ?? row.source },
                            set: { titles[row.id] = String($0.prefix(120)) }), axis: .vertical)
                            .lineLimit(1...4)
                    }
                    if let edit = titles[row.id], edit != row.source {
                        Text(verbatim: row.source).font(.caption).foregroundStyle(.secondary)
                    }
                    Button { open(row.message) } label: {
                        Label(row.message.subject.isEmpty ? row.message.sender : row.message.subject, systemImage: "envelope")
                            .font(.caption).lineLimit(2)
                    }
                }
            }
            if list.lines.contains(where: { !selected.contains($0.id) }) {
                DisclosureGroup("Other excerpts", isExpanded: $more) {
                    ForEach(list.lines.filter { !selected.contains($0.id) }) { row in
                        Button { selected.insert(row.id) } label: {
                            HStack {
                                Image(systemName: "plus.circle")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: row.source).foregroundStyle(.primary)
                                    Text(verbatim: row.message.subject).font(.caption).foregroundStyle(.secondary)
                                }
                            }.multilineTextAlignment(.leading).padding(.vertical, 4)
                        }.buttonStyle(.plain)
                    }
                }
            }
            if list.lines.isEmpty { Text("No supported text found. Open the original in Mail.") }
        }.disabled(loading || session.running)
    }

    private var timing: some View {
        Panel("Processing time") {
            if let window {
                Text(window.interval.start.formatted(date: .abbreviated, time: .omitted) + " · " +
                     window.interval.start.formatted(date: .omitted, time: .shortened) + " – " +
                     window.interval.end.formatted(date: .omitted, time: .shortened))
                    .font(.subheadline).foregroundStyle(.secondary)
                if slots.isEmpty {
                    Text("No free slot selected. Check again or set a time manually.").font(.footnote)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 137))], spacing: 10) {
                        ForEach(slots, id: \.self) { time in
                            Button { start = time } label: {
                                let end = time.addingTimeInterval(Double(window.minutes) * 60)
                                Text(time.formatted(date: .omitted, time: .shortened) + " – " +
                                     end.formatted(date: .omitted, time: .shortened))
                                    .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                    .foregroundStyle(start == time ? Color.white : Color.apxel)
                                    .background(start == time ? Color.indigo : Color.apxel.opacity(0.1), in: Capsule())
                            }.accessibilityAddTraits(start == time ? .isSelected : [])
                        }
                    }
                }
                HStack {
                    Button("Check again") { check(window) }
                    Spacer()
                    Button("Set manually") { self.window = nil; start = nil; failure = nil }
                }.font(.footnote)
            } else {
                DatePicker("Remind me", selection: $manual, in: Date()...)
                Button("Check tomorrow afternoon") {
                    if let window = MailTimeWindow.tomorrowAfternoon() { check(window) }
                }
            }
            Text("This sets a shared reminder time. It does not reserve a calendar event or infer a deadline.")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(session.running)
    }

    private func savePanel(_ list: MailTaskList) -> some View {
        let names = list.lines.filter { selected.contains($0.id) }.map { titles[$0.id] ?? $0.source }
        let time = window == nil ? manual : start
        let valid = time.flatMap { MailReminderBatch(titles: names, start: $0, minutes: window?.minutes) }
        return VStack(spacing: 8) {
            if !names.isEmpty && time != nil && valid == nil {
                Text("Use a different, nonempty title for each reminder.").font(.footnote).foregroundStyle(.orange)
            }
            Button {
                guard let valid else { return }
                session.reviewMailBatch(valid)
                confirming = true
            } label: {
                Label("Review \(names.count) reminders", systemImage: "bell.badge").padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).disabled(valid == nil || session.running)
            .confirmationDialog("Save these reminders?", isPresented: $confirming, titleVisibility: .visible,
                                presenting: session.pendingMailBatch) { batch in
                Button("Save to Reminders") { save(batch) }
                Button("Cancel", role: .cancel) { session.reviewMailBatch(nil) }
            } message: { batch in
                let date = batch.reminders[0].start.formatted(date: .abbreviated, time: .shortened)
                Text(verbatim: ([date] + batch.reminders.map(\.title)).joined(separator: "\n"))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
    }

    private func stop() {
        job?.cancel()
        job = nil
        if analyzing { scheduler.cancel() }
        session.reviewMailBatch(nil)
        analyzing = false
        loading = false
    }

    private func load() {
        loading = true
        failure = nil
        job = Task {
            defer { if !Task.isCancelled { loading = false; analyzing = false; job = nil } }
            do {
                let previews = try await fetch()
                try Task.checkCancellation()
                let items = MailTaskList(messages: messages, previews: previews)
                analyzing = true
                modelName = scheduler.selected(for: .mailTasks)?.displayName
                let (picks, limited) = try await scheduler.selectMailTasks(items)
                try Task.checkCancellation()
                analyzing = false
                incomplete = limited
                selected = picks
                more = picks.isEmpty
                list = items
                if !items.lines.isEmpty, let range = MailTimeWindow(request) { try await lookup(range) }
            } catch { if !Task.isCancelled { report(error) } }
        }
    }

    private func check(_ range: MailTimeWindow) {
        loading = true
        job = Task {
            defer { if !Task.isCancelled { loading = false; job = nil } }
            do { try await lookup(range) } catch { if !Task.isCancelled { report(error) } }
        }
    }

    private func lookup(_ range: MailTimeWindow) async throws {
        window = range
        failure = nil
        start = nil
        slots = []
        let available = try await session.openings(for: range)
        slots = available
        start = available.first
    }

    private func save(_ batch: MailReminderBatch) {
        job = Task {
            defer { job = nil }
            do {
                try await session.confirmMailBatch(batch)
                saved = batch
            } catch {
                if case ScheduleError.conflicts = error { slots = []; start = nil }
                if !Task.isCancelled { report(error) }
            }
        }
    }

    private func report(_ error: Error) {
        needsSettings = false
        if let error = error as? InboxError { failure = error.explanation; return }
        switch error as? ScheduleError {
        case .calendarAccess:
            failure = word("Allow calendar access in Settings. Checking availability needs full access.")
            needsSettings = true
        case .reminderAccess:
            failure = word("Allow Reminders access in Settings.")
            needsSettings = true
        case .conflicts: failure = word("That slot is now busy. Check availability again.")
        case .noDestination: failure = word("Set up a writable default calendar or reminder list first.")
        case .invalidDraft: failure = word("Check the time and title. No changes were made.")
        default: failure = error.localizedDescription
        }
    }
}
