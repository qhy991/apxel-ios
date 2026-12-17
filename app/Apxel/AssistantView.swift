import ApxelKit
import AVFoundation
import PhotosUI
import SwiftUI
import os

struct AssistantView: View {
    let session: AssistantSession
    let scheduler: AssistantScheduler
    let models: [ApxelModel]
    let preferred: String?
    @Binding var working: Bool
    let inbox: InboxStore
    let deploy: (String?) -> Void

    @State private var input = ""
    @State private var request = ""
    @State private var requestID = UUID()
    @State private var history = false
    @State private var call: OmniCallMode?
    private static let memoryStore = MemoryStore()
    private var memory: MemoryStore { Self.memoryStore }
    @State private var reviews = TaskReviews()
    @State private var importedText = false
    @State private var suggestedFact = ""
    @State private var showMemory = false
    @State private var needsOmni = false
    private var omni: ApxelModel? { models.first { $0.entry == ModelManifest.lfm3Omni && $0.isPlaced && $0.hasEngine } }
    @State private var alerts = AgentAlerts.shared
    @State private var photo: PhotosPickerItem?
    @State private var choosingImage = false
    @State private var media = AssistantMedia()
    @State private var recorder = Recorder()
    @State private var voice = VoiceCommand()
    @State private var recoveredVoice: VoiceCommand.Transcript?
    @State private var keyboardMode = false
    @State private var needsSpeech = false
    @State private var microphoneDenied = false
    @State private var message = ""
    @State private var mediaJob: Task<Void, Never>?
    @State private var reply = ""
    @State private var meeting: AssistantReceipt?
    @State private var conversationJob: Task<Void, Never>?
    @State private var mailJob: Task<Void, Never>?
    @State private var routeInfo = ""
    @State private var planningMillis = 0
    @State private var planningTurns = 0
    @State private var inviting = false
    @AppStorage("assistant.planner") private var plannerID = ""
    @AppStorage("assistant.agentEnabled") private var agentEnabled = true
    @FocusState private var typing: Bool
    @Environment(\.scenePhase) private var phase

    private var busy: Bool { session.running || working || scheduler.work != nil }
    private var reviewTicket: Int? {
        guard memory.reflecting, phase == .active, !busy, !typing, !history, !showMemory, call == nil,
              !needsOmni, voice.phase == .idle, !alerts.checking else { return nil }
        return reviews.ticket
    }

    private var monitor: Bool {
        alerts.enabled && call == nil && !showMemory && !needsOmni && phase == .active && home && !alerts.presented && !typing &&
            input.isEmpty && voice.phase == .idle && !history && !working
    }
    private var home: Bool { session.output == .home && session.problem == nil }
    private var installed: [ModelEntry] {
        models.filter { $0.isPlaced && $0.hasEngine }.map(\.entry)
    }
    private var speechModel: ApxelModel? {
        guard let entry = scheduler.selected(for: .transcription) else { return nil }
        return models.first { $0.entry == entry }
    }
    private var planner: ModelEntry? { scheduler.selected(for: .planning) }
    private func configure() {
        guard let store = models.first?.store else { return }
        scheduler.configure(installed: installed, preferred: preferred, store: store, planner: plannerID)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Color.clear.frame(height: 0).id("top")
                        if home {
                            welcome
                        } else {
                            if !request.isEmpty {
                                Text(request).lineLimit(5).textSelection(.enabled)
                                    .padding(.horizontal, 16).padding(.vertical, 11)
                                    .background(Color.apxel.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            if !routeInfo.isEmpty {
                                Label(routeInfo, systemImage: "sparkles").font(.footnote).foregroundStyle(Color.apxel)
                            }
                            result
                            if let error = session.problem { problem(error) }
                        }
                    }.padding(.horizontal, 18).padding(.bottom, 22)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: session.output) {
                    proxy.scrollTo("top", anchor: .top)
                    reviewResult()
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .bottom) { composer }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 7) {
                        Image("ApxelMark").resizable().scaledToFit().frame(width: 27, height: 27)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        Text(verbatim: "Apxel").font(.system(.headline, design: .rounded)).fixedSize()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { alerts.presented = true } label: {
                        Label("Proactive alerts", systemImage: alerts.enabled ? "bell.badge.fill" : "bell")
                    }.disabled(voice.phase != .idle)
                    Button { history = true } label: { Label("Activity", systemImage: "clock.arrow.circlepath") }
                        .disabled(voice.phase != .idle)
                    if !home || !input.isEmpty || !message.isEmpty {
                        Button { clear() } label: { Label("New task", systemImage: "square.and.pencil") }
                            .disabled(busy)
                    }
                }
            }
            .sheet(isPresented: $history) {
                NavigationStack {
                    List {
                        if session.receipts.isEmpty {
                            Text("Events and reminders saved in this session appear here.")
                        } else {
                            ForEach(session.receipts) { ReceiptRow(receipt: $0) }
                            Button("Clear activity", role: .destructive) {
                                session.clearHistory()
                                history = false
                                clear()
                            }.disabled(busy)
                            Text("Clearing activity keeps events and reminders in their apps.").font(.footnote)
                        }
                    }.navigationTitle("Activity")
                    .toolbar { Button("Done") { history = false } }
                }.presentationDetents([.medium, .large])
            }
        }
        .reuseWhileVisible(scheduler.engine)
        .fullScreenCover(item: $call) { mode in
            if let omni { AssistantCall(model: omni, mode: mode, memory: memory) }
        }
        .sheet(isPresented: $showMemory) {
            MemorySettings(store: memory, initial: suggestedFact, status: reviews.status)
        }
        .task(id: phase == .active && memory.enabled && !memory.entries.isEmpty) {
            if phase == .active && memory.enabled && !memory.entries.isEmpty {
                await memory.prepareRetrieval()
            } else {
                await memory.releaseRetrieval()
            }
        }
        .task(id: reviewTicket) {
            guard reviewTicket != nil else { return }
            await reviews.process(memory, model: omni)
        }
        .onChange(of: memory.reflecting) { reviews.discard() }
        .onChange(of: session.receipts.map(\.id)) { old, new in
            if old.count < new.count {
                for receipt in session.receipts.prefix(new.count - old.count) {
                    reviews.append(.result(receipt.reminder ? .reminder : .event), to: memory, session: receipt.id)
                }
            }
        }
        .onChange(of: memory.revision) {
            if showMemory { reviews.discard() }
            if !busy { scheduler.release() }
        }
        .alert("Omni is required for calls", isPresented: $needsOmni) {
            Button("Deploy") { deploy(ModelManifest.lfm3Omni.id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Install Omni on your iPhone to make private voice and video calls to the assistant.") }
        .task(id: monitor) {
            guard monitor else { return }
            try? await Task.sleep(for: .seconds(6))
            while !Task.isCancelled && monitor {
                if !busy { await alerts.check(scheduler, inbox: inbox) }
                try? await Task.sleep(for: .seconds(900))
            }
        }
        .onChange(of: monitor) { if !monitor { alerts.interrupt(scheduler) } }
        .onChange(of: input) {
            if recoveredVoice?.text != input { recoveredVoice = nil }
        }
        .onChange(of: installed, initial: true) { configure() }
        .onChange(of: preferred) { configure() }
        .onChange(of: plannerID) { configure() }
        .onChange(of: photo) { readPhoto() }
        .photosPicker(isPresented: $choosingImage, selection: $photo, matching: .images)
        .onChange(of: phase, initial: true) {
            if phase == .active { if memory.failed { memory.reload() }; inbox.activate() }
            else { cancelVoice() }
            if phase == .background { reviews.discard(); inbox.cancel(); cancel(); scheduler.release() }
        }
        .onDisappear { recoveredVoice = nil; cancel(); scheduler.release() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
            cancelVoice()
        }
        .alert("Voice input needs a model", isPresented: $needsSpeech) {
            Button("Install Whisper for voice input") { deploy(ModelManifest.whisperLargeV3Turbo.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Install Whisper or Omni in Deploy to recognize speech on this iPhone.")
        }
        .alert("Microphone access needed", isPresented: $microphoneDenied) {
            Button("Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow microphone access for Apxel in Settings to record audio.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            scheduler.release()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            scheduler.releaseConstrainedPlanner()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            scheduler.releaseConstrainedPlanner()
        }
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("How can I help?")
                .font(.system(.title, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            let callLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            callLayout {
                tile("Voice call", "phone.fill", .green) { launchCall(.voice) }
                tile("Video call", "video.fill", .blue) { launchCall(.video) }
                tile("Long-term memory", "brain.head.profile", .apxel) { suggestedFact = ""; showMemory = true }
            }
            VStack(spacing: 0) {
                Button { send(word("Show my agenda today")) } label: {
                    HStack(spacing: 14) {
                        VStack(spacing: 0) {
                            Text(Date.now, format: .dateTime.month(.abbreviated)).font(.caption.bold())
                            Text(Calendar.current.component(.day, from: Date()), format: .number).font(.system(.title2, design: .rounded, weight: .bold))
                        }
                        .foregroundStyle(Color(red: 0.31, green: 0.19, blue: 0.78)).padding(6)
                        .frame(minWidth: 54, minHeight: 56).background(.white, in: RoundedRectangle(cornerRadius: 15))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Today’s agenda").font(.title3.bold())
                            Text(Date.now, format: .dateTime.weekday(.wide))
                                .font(.subheadline).foregroundStyle(.white.opacity(0.88))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").font(.body.bold())
                            .frame(width: 36, height: 36).background(.white.opacity(0.17), in: Circle())
                    }
                    .foregroundStyle(.white).padding(16)
                    .background {
                        LinearGradient(colors: [Color(red: 0.27, green: 0.15, blue: 0.74),
                                                Color(red: 0.43, green: 0.32, blue: 0.89)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            .overlay(alignment: .trailing) {
                                ZStack {
                                    ForEach(0..<3) { i in
                                        let size = 100 + CGFloat(i * 48)
                                        Circle().stroke(.white.opacity(0.12), lineWidth: 1.5)
                                            .frame(width: size, height: size)
                                    }
                                }.frame(width: 36, height: 36).padding(.trailing, 16)
                            }.clipped()
                    }
                }.buttonStyle(.plain)
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                layout {
                    shortcut("Find free time", "One hour tomorrow afternoon", "clock") {
                        send(word("Find an hour of free time tomorrow afternoon"))
                    }
                    Divider().padding(typeSize.isAccessibilitySize ? .horizontal : .vertical, 12)
                    shortcut("Meeting prep", "30 min before each meeting tomorrow", "checklist") {
                        send(word("Reserve 30 minutes before each meeting tomorrow for prep"))
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))

            let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
            actions {
                tile("Event", "calendar.badge.plus", .apxel) { prepare(.event) }
                tile("Reminder", "bell.badge", .orange) { prepare(.reminder) }
                tile("Email", "envelope", .blue) { send(word("Email")) }
            }
            VStack(spacing: 0) {
                InboxCard(store: inbox) { send(word("163 Inbox")) }
                Divider().padding(.leading, 70)
                ExpenseCard()
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
            VStack(alignment: .leading, spacing: 8) {
                Text("Try asking").foregroundStyle(.secondary).font(.subheadline.weight(.semibold))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        suggestion(word("Weather forecast"), icon: "cloud.sun.fill") {
                            send(word("Weather forecast"))
                        }
                        suggestion(word("Maps & directions"), icon: "map.fill") { send(word("Maps & directions")) }
                        suggestion(word("Contacts"), icon: "person.crop.circle") { send(word("Contacts")) }
                        suggestion(word("Shortcuts"), icon: "square.stack.3d.up") { send(word("Shortcuts")) }
                        if !inbox.address.isEmpty {
                            let followUp = word("Find tasks in today’s email and free time tomorrow afternoon")
                            suggestion(followUp, icon: "tray.full") { send(followUp) }
                        }
                        ForEach([word("Analyze my spending this month"), word("How much did I spend on coffee this month?"),
                                 word("List possible recurring charges"), word("Where did I spend the most over the last three months?"),
                                 word("Compare weekend and weekday spending"), word("Show unusual expenses")], id: \.self) { question in
                            suggestion(question, icon: "sparkles") { send(question, useAgent: agentEnabled) }
                        }
                        let example = word("Schedule a project review tomorrow at 3pm for 30 minutes")
                        suggestion(example, icon: "arrow.up.left") {
                            input = example
                            keyboardMode = true
                            typing = true
                        }
                    }
                }
            }
        }.disabled(busy)
    }

    private func launchCall(_ mode: OmniCallMode) {
        guard omni != nil else { needsOmni = true; return }
        scheduler.release()
        call = mode
    }

    private func suggestion(_ text: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon)
                .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(minHeight: 44)
                .background(Color.apxel.opacity(0.08), in: Capsule())
        }
    }

    private func shortcut(_ title: LocalizedStringKey, _ subtitle: LocalizedStringKey, _ icon: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Label(title, systemImage: icon).font(.subheadline.bold()).foregroundStyle(Color.apxel)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 13).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func tile(_ title: LocalizedStringKey, _ icon: String, _ color: Color,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.title2).foregroundStyle(color)
                Text(title).font(.subheadline.weight(.medium)).minimumScaleFactor(0.8)
            }.frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var result: some View {
        switch session.output {
        case .system(let request):
            SystemActionCard(request: request) { address in
                send("Email " + address)
            }.id(requestID)
        case .weather(let query):
            WeatherCard(query: query).id(requestID)
        case .expenses(let query):
            ExpenseAnswer(query: query, scheduler: scheduler)
        case .home: EmptyView()
        case .proposed(let action):
            AssistantProposalView(session: session, action: action) {
                approve(action)
            }
        case .preparations(let day, let minutes, let rows):
            MeetingPreparationView(session: session, day: day, minutes: minutes, list: rows)
        case .review:
            if let draft = session.draft {
                if let options = session.booking, options.minutes == draft.minutes {
                    BookingChoicesView(session: session, options: options)
                }
                AssistantSchedule(session: session, draft: draft)
            }
            if session.preparationRequest != nil { backToPreparation }
        case .agenda(let window, let items):
            Panel("Agenda") {
                Text(window.start.formatted(date: .complete, time: .omitted)).foregroundStyle(.secondary)
                if Calendar.current.dateInterval(of: .day, for: window.start) != window {
                    Text(range(window)).font(.footnote)
                }
                if items.isEmpty { Text("No events in this time range.") }
                ForEach(items) { item in
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.headline)
                        Text(item.allDay ? word("All day") : range(item.interval))
                            .foregroundStyle(Color.apxel).monospacedDigit()
                        if !item.busy { Text("Free").font(.caption) }
                    }
                }
                Button("New event") { prepare(.event, on: window.start) }.buttonStyle(.bordered)
            }
        case .openings(let window, let options, let minutes):
            Panel("Available times") {
                Text(window.start.formatted(date: .complete, time: .omitted))
                Text(range(window)).font(.footnote).foregroundStyle(.secondary)
                if let booking = session.booking {
                    BookingChoicesView(session: session, options: booking)
                } else {
                    if options.isEmpty { Text("No matching time in this window.") }
                    else { Text("Tap a time to prepare a \(minutes) min event.").font(.footnote).foregroundStyle(.secondary) }
                    ForEach(options, id: \.start) { option in
                        Button {
                            var d = ScheduleDraft(kind: .event, title: "", start: option.start, minutes: minutes)
                            d.requiresFreeTime = true
                            session.review(d)
                        } label: {
                            HStack {
                                Text(range(option)).monospacedDigit()
                                Spacer()
                                Image(systemName: "plus.circle")
                            }.padding(12).background(Color.apxel.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
        case .saved, .alarm:
            if let receipt = session.receipts.first {
                Panel {
                    if case .alarm(let offset) = session.output {
                        ReceiptRow(receipt: receipt)
                        Button("Add alert \(offset) min before") { Task {
                                await session.confirmAlarm(offset)
                                if session.output == .saved, session.problem == nil {
                                    reviews.append(.result(.alarm), to: memory, session: receipt.id)
                                }
                            } }
                            .buttonStyle(.borderedProminent).disabled(busy)
                    } else {
                        Label(receipt.reminder ? word("Reminder saved") : word("Added to Calendar"),
                              systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        ReceiptRow(receipt: receipt)
                        if session.preparationRequest != nil { backToPreparation }
                        else if !receipt.reminder {
                            Button(session.savedInvitation ? word("Review invitation") : word("Draft a reply")) {
                                send(word("Email") + " · " + receipt.title + " · " +
                                     receipt.date.formatted(date: .complete, time: .shortened), meeting: receipt)
                            }.buttonStyle(.bordered)
                        }
                        Button("New task") { clear() }
                    }
                }
            }
        case .inbox:
            InboxView(store: inbox, scheduler: scheduler, session: session, request: InboxRequest(request))
                .id(requestID)
        case .mail(let draft):
            AssistantMail(draft: draft, scheduler: scheduler, meeting: meeting, inviting: inviting, writing: $working, job: $mailJob,
                          completed: { reviews.append(.result($0), to: memory, session: requestID) })
                .id(request)
        case .clarify:
            Panel("Please check the details") {
                if session.planFailed {
                    Text("The model couldn’t produce a valid plan. No calendar was read or changed.")
                    Button("Edit request") { input = request; typing = true }
                } else {
                    Text("Use one date and time, or fill in a draft below. No changes were made.")
                }
                Button("New event") { prepare(.event) }
                Button("New reminder") { prepare(.reminder) }
            }
        case .conversation:
            Panel("On-device chat") {
                if let entry = scheduler.selected(for: .conversation) {
                    Text(entry.displayName).font(.footnote).foregroundStyle(.secondary)
                    Text("Chat replies don’t perform actions.").font(.caption).foregroundStyle(.secondary)
                    MarkdownReply(scheduler.current?.streamingText ?? reply).equatable()
                } else {
                    Text("Install a chat model for open questions. Calendar and reminders work without one.")
                    Button("Deploy") { deploy(nil) }
                }
            }
        }
    }

    private var backToPreparation: some View {
        Button("Check remaining meetings") {
            Task { await session.refreshPreparations() }
        }.buttonStyle(.bordered).disabled(busy)
    }

    private func range(_ interval: DateInterval) -> String {
        let endStyle: Date.FormatStyle.DateStyle = Calendar.current.isDate(interval.start, inSameDayAs: interval.end)
            ? .omitted : .abbreviated
        return interval.start.formatted(date: .omitted, time: .shortened) + " – " +
            interval.end.formatted(date: endStyle, time: .shortened)
    }

    @ViewBuilder private func problem(_ error: Error) -> some View {
        let issue = error as? ScheduleError
        if case .conflicts = issue {
            EmptyView()
        } else {
            Panel {
                switch issue {
                case .calendarAccess, .reminderAccess:
                    Text(issue == .calendarAccess ? word("Allow calendar access in Settings. Checking availability needs full access.") :
                            word("Allow Reminders access in Settings."))
                    Button("Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                case .noDestination: Text("Set up a writable default calendar or reminder list first.")
                case .invalidDraft: Text("Check the time and title. No changes were made.")
                case .staleEvent: Text("This event changed. Check it in Calendar.")
                default: Text(error.localizedDescription)
                }
                if session.draft == nil { Button("New task") { clear() } }
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if voice.phase != .idle {
                Text(voice.phase == .cancelling ? word("Slide back to continue") :
                     voice.phase == .transcribing ? word("Recognizing speech on device") : word("Slide up to cancel · 30s max"))
                    .font(.footnote).foregroundStyle(.secondary)
            } else if scheduler.work == .planning {
                ProgressView("Planning on device…")
            } else if busy && !recorder.recording {
                ProgressView()
            } else if let planner {
                HStack {
                    Picker("Request mode", selection: $agentEnabled) {
                        Text("Agent").tag(true)
                        Text("Quick mode").tag(false)
                    }.pickerStyle(.segmented).frame(maxWidth: 190)
                    Spacer()
                    if agentEnabled {
                        Menu {
                            Picker("Agent model", selection: $plannerID) {
                                Text("Automatic").tag("")
                                ForEach(AssistantRouting.planners.filter { installed.contains($0) }) { model in
                                    Text(model.displayName).tag(model.id)
                                }
                            }
                            if !installed.contains(ModelManifest.botPsy) {
                                Button("Install BotPsy") { deploy(ModelManifest.botPsy.id) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(planner.displayName).lineLimit(1).minimumScaleFactor(0.8)
                                Image(systemName: "chevron.up.chevron.down")
                            }.font(.caption.weight(.medium))
                        }.disabled(busy)
                    }
                }
            } else if !recorder.recording {
                Button("Quick mode · Install an Agent model") { deploy(ModelManifest.botPsy.id) }
                    .font(.footnote)
            }
            if alerts.checking {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking on device…")
                    Spacer()
                    Button("Stop") { alerts.pause(scheduler) }
                }.font(.footnote)
            }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if let recoveredVoice, let original = recoveredVoice.original, input == recoveredVoice.text {
                Button("Use first transcript") {
                    input = original
                    message = word("Check the text before sending.")
                }.font(.footnote)
            }
            if voice.phase != .idle || (!keyboardMode && input.isEmpty && !typing && !working) {
                voiceBar
            } else {
                keyboardBar
            }
        }.padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider().opacity(0.5) }
    }

    private var keyboardBar: some View {
        HStack(alignment: .bottom, spacing: 9) {
            if input.isEmpty && !busy {
                Button { typing = false; keyboardMode = false } label: {
                    Label("Hold to talk", systemImage: "waveform").labelStyle(.iconOnly).frame(width: 32, height: 40)
                }
            } else {
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Read screenshot", systemImage: "photo").labelStyle(.iconOnly).frame(width: 32, height: 40)
                }.disabled(busy)
            }
            TextField("Ask or add a task", text: $input, axis: .vertical)
                .lineLimit(1...5).focused($typing).padding(.vertical, 10).disabled(busy)
                .onAppear { if keyboardMode && !busy { typing = true } }
            if recorder.recording {
                Button { recorder.stop() } label: { Label("Stop", systemImage: "stop.circle.fill") }
                    .foregroundStyle(.red).labelStyle(.iconOnly).font(.title)
            } else if working {
                Button { cancel() } label: { Label("Stop", systemImage: "stop.circle") }.labelStyle(.iconOnly).font(.title)
            } else {
                Menu {
                    Button("Read screenshot") { choosingImage = true }
                    if speechModel != nil { Button("Record voice") { record() } }
                    else { Button("Install Whisper for voice input") { deploy(ModelManifest.whisperLargeV3Turbo.id) } }
                    Button("New event") { prepare(.event) }
                    Button("New reminder") { prepare(.reminder) }
                } label: {
                    Label("Voice and actions", systemImage: "plus.circle").labelStyle(.iconOnly).frame(width: 28, height: 40)
                }
                Button { send(input, useAgent: agentEnabled) } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill").font(.largeTitle).labelStyle(.iconOnly)
                        .frame(height: 40)
                }.disabled(busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.font(.title3).padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26))
            .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.primary.opacity(0.08)))
    }

    private var voiceBar: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Read screenshot", systemImage: "photo").labelStyle(.iconOnly)
                    .font(.title2).frame(width: 46, height: 46)
            }.disabled(busy)
            VoiceCommandButton(phase: voice.phase, elapsed: recorder.elapsed, level: recorder.level,
                               start: startVoice, move: { voice.move(up: $0) },
                               release: releaseVoice, cancel: cancelVoice, hint: voiceHint)
            if voice.phase == .idle {
                Button { keyboardMode = true } label: {
                    Label("Type a command", systemImage: "keyboard").labelStyle(.iconOnly)
                        .font(.title2).frame(width: 46, height: 46)
                }.disabled(busy).accessibilityIdentifier("assistant.keyboard")
            } else {
                Button(action: cancelVoice) {
                    Label("Cancel", systemImage: "xmark.circle").labelStyle(.iconOnly)
                        .font(.title2).frame(width: 46, height: 46)
                }
            }
        }
    }

    private func voiceHint() {
        guard !busy else { return }
        if speechModel == nil { needsSpeech = true }
        else { message = word("Hold to speak. Release to send, or slide up to cancel.") }
    }

    private func startVoice() {
        guard !busy, phase == .active, voice.phase == .idle, input.isEmpty else { return }
        guard let model = speechModel else { needsSpeech = true; return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .undetermined:
            // A permission prompt breaks the current touch. Never start recording after the lift.
            Task { @MainActor in
                if await AVAudioApplication.requestRecordPermission() {
                    message = word("Microphone ready. Hold to talk.")
                } else { microphoneDenied = true }
            }
            return
        default: microphoneDenied = true; return
        }
        voice.begin()
        working = true
        message = ""
        let plan = agentEnabled
        mediaJob = Task {
            var command: String?
            defer {
                voice.cancel()
                working = false
                mediaJob = nil
                if let command, !Task.isCancelled, phase == .active {
                    send(command, useAgent: plan, spoken: true)
                }
            }
            guard !Task.isCancelled else { return }
            guard let file = await recorder.record(seconds: RecordingPlan.longestSeconds,
                                                   detectSpeech: true, holdToTalk: true) else {
                if !Task.isCancelled { message = recorder.failure.map(describe) ?? word("Recording stopped.") }
                return
            }
            defer { try? FileManager.default.removeItem(at: file) }
            guard !Task.isCancelled else { return }
            guard voice.phase == .transcribing else {
                message = word("Recording stopped before release. Nothing sent.")
                return
            }
            // A cancelled hold needs no model switch. Check headroom only on release.
            scheduler.prepareForVoice(speech: model.entry, useAgent: plan, availableBytes: os_proc_available_memory())
            defer { scheduler.finishVoice(availableBytes: os_proc_available_memory()) }
            do {
                let transcript = try await media.readCommand(file, engine: scheduler.engine, store: model.store, entry: model.entry)
                try Task.checkCancellation()
                switch voice.resolve(transcript, active: phase == .active) {
                case .send(let value): command = value
                case .discard: message = word("No speech detected. Try again closer to the microphone.")
                case .review(let value):
                    input = value
                    keyboardMode = true
                    if transcript.original != nil {
                        recoveredVoice = transcript
                        message = word("Retried on device. Check the new transcript before sending.")
                    } else if !transcript.complete {
                        message = word("The transcript may be incomplete. Check it before sending.")
                    } else {
                        message = word("Speech may have repeated. Check the text before sending.")
                    }
                }
            } catch {
                if !Task.isCancelled { message = describe(Failure(error)) }
            }
        }
    }

    private func releaseVoice() {
        guard voice.phase == .holding || voice.phase == .cancelling else { return }
        if voice.release(recording: recorder.recording, active: phase == .active) {
            recorder.stop()
        } else {
            recorder.cancel()
            mediaJob?.cancel()
            message = word("Nothing sent.")
        }
    }

    private func cancelVoice() {
        guard voice.phase != .idle else { return }
        voice.cancel()
        recorder.cancel()
        mediaJob?.cancel()
        message = word("Nothing sent.")
    }


    private func reviewResult() {
        let outcome: MemoryOutcome
        guard session.problem == nil else { return }
        switch session.output {
        case .agenda: outcome = .agenda
        case .openings, .preparations: outcome = .openings
        case .expenses: outcome = .expenses
        case .weather: outcome = .weather
        case .inbox: outcome = .inbox
        case .system: outcome = .handoff
        default: return
        }
        reviews.append(.result(outcome), to: memory, session: requestID)
    }

    private func clear() {
        guard !busy else { return }
        reviews.newSession()
        importedText = false
        // The planner already cleared its history. Reuse its weights for the next task.
        if scheduler.current?.messages.isEmpty != true || !agentEnabled { scheduler.release() }
        session.reset()
        meeting = nil
        routeInfo = ""
        input = ""
        keyboardMode = false
        request = ""
        reply = ""
        message = ""
        typing = false
    }

    private func prepare(_ kind: ScheduleDraft.Kind, on day: Date? = nil) {
        clear()
        let calendar = Calendar.current
        let next = calendar.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime)!
        let start = day.flatMap { calendar.isDateInToday($0) ? nil : calendar.date(bySettingHour: 9, minute: 0, second: 0, of: $0) }
        session.review(ScheduleDraft(kind: kind, title: "", start: start ?? next))
    }

    private func resolver(spoken: Bool = false) -> AssistantSession.Resolver {
        { prompt in
            planningTurns += 1
            defer { planningMillis += Int((scheduler.lastSeconds ?? 0) * 1000) }
            return try await scheduler.generate(prompt, for: .planning, spoken: spoken)
        }
    }

    private func approve(_ action: AssistantAction) {
        guard !busy else { return }
        working = true
        conversationJob = Task {
            defer { working = false; conversationJob = nil }
            await session.acceptProposal(action, resolve: resolver())
            if !Task.isCancelled { updateRoute() }
        }
    }

    private func updateRoute() {
        if case .system(let request) = session.output {
            if request.modelSelected, let model = scheduler.lastModel {
                routeInfo = request.action.title + " · " + model + " · " + word("\(planningMillis) ms")
            } else if planningTurns > 0 { routeInfo = word("Quick mode") }
            return
        }
        if case .expenses(let query) = session.output {
            if query.modelSelected, let model = scheduler.lastModel {
                routeInfo = query.tool.label + " · " + model + " · " + word("\(planningMillis) ms")
            } else if planningTurns > 0 { routeInfo = word("Quick mode") }
            return
        }
        if planningTurns > 0, session.tool != nil || session.planFailed, let model = scheduler.lastModel {
            let elapsed = planningMillis
            let action: String = switch session.tool {
            case .agenda: word("Show events")
            case .free: word("Find free time")
            case .block: word("Find free time")
            case .prep: word("Meeting prep")
            case .event: word("New event")
            case .reminder: word("New reminder")
            case .mail: word("Email draft")
            case .chat: word("On-device chat")
            case .weather: word("Weather forecast")
            case nil: word("Please check the details")
            }
            let steps = planningTurns > 1 ? word("\(planningTurns) model calls") + " · " : ""
            routeInfo = steps + action + " · " + model + " · " + word("\(elapsed) ms")
        }
    }

    private func send(_ value: String, useAgent: Bool = false, spoken: Bool = false, meeting: AssistantReceipt? = nil) {
        guard !busy else { return }
        input = ""
        keyboardMode = false
        message = ""
        reply = ""
        typing = false
        requestID = UUID()
        request = value
        inviting = meeting != nil && session.savedInvitation
        self.meeting = meeting
        planningMillis = 0
        planningTurns = 0
        routeInfo = ""
        if !importedText, let fact = PersonalMemory.requested(value) {
            let saved = memory.save(fact)
            message = saved ? word("Saved in memory") : word("Check memory settings to save this preference.")
            if !saved { suggestedFact = fact; showMemory = true }
            request = ""
            session.reset()
            return
        }
        let eligible = !importedText
        importedText = false
        let plan = useAgent && planner != nil
        working = true
        conversationJob = Task {
            defer { working = false; conversationJob = nil }
            await session.submit(value, autoRead: plan && AssistantCalendar.canRead, resolve: plan ? resolver(spoken: spoken) : nil)
            guard !Task.isCancelled else { return }
            updateRoute()
            if plan, session.tool == nil, session.output == .review {
                routeInfo = word("Local draft review")
            }
            if case .system = session.output { return }
            if case .expenses = session.output { return }
            guard case .conversation = session.output else {
                if session.tool == nil { scheduler.release() }
                return
            }
            guard scheduler.selected(for: .conversation) != nil else { return }
            do {
                let prompt = eligible ? await memory.personalizedPrompt(value) : value
                try Task.checkCancellation()
                reply = try await scheduler.generate(prompt, for: .conversation)
                if eligible && !Task.isCancelled && !reply.isEmpty { reviews.append(.message(value), to: memory) }
            } catch is CancellationError {
                return
            } catch {
                message = describe(Failure(error))
            }
        }
    }

    private func cancel() {
        cancelVoice()
        recorder.cancel()
        mediaJob?.cancel()
        mailJob?.cancel()
        conversationJob?.cancel()
        scheduler.cancel()
    }

    private func readPhoto() {
        guard let photo, !busy else { return }
        self.photo = nil
        startMedia {
            guard let data = try await photo.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
            let text = try await media.readImage(data)
            importedText = true
            return text
        }
    }

    private func record() {
        guard !busy, let model = speechModel else { return }
        scheduler.release()
        startMedia {
            guard let file = await recorder.record(seconds: 30, detectSpeech: true) else {
                throw EngineError.refused(recorder.failure.map(describe) ?? word("Recording stopped."))
            }
            defer { try? FileManager.default.removeItem(at: file) }
            return try await media.readAudio(file, engine: scheduler.engine, store: model.store, entry: model.entry)
        }
    }

    private func startMedia(_ operation: @escaping @MainActor () async throws -> String) {
        working = true
        message = ""
        mediaJob = Task {
            defer { working = false; mediaJob = nil }
            do {
                let text = try await operation()
                try Task.checkCancellation()
                input += (input.isEmpty ? "" : "\n") + text
                message = word("Check the text before sending.")
                typing = true
            } catch {
                if !Task.isCancelled { message = Failure(error).message }
            }
        }
    }
}
