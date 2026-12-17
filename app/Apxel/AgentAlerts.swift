import ApxelKit
import BackgroundTasks
import SwiftUI
import UserNotifications

/// Agent decisions happen while Metal is available. iOS owns pending delivery.
@MainActor @Observable
final class AgentAlerts {
    static let shared = AgentAlerts()
    nonisolated static let prefix = "org.example.apxel.attention."
    nonisolated static let refreshID = "org.example.apxel.attention"
    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard
    var presented = false
    private(set) var city = UserDefaults.standard.string(forKey: "alerts.city") ?? ""
    private(set) var mail = UserDefaults.standard.bool(forKey: "alerts.mail")
    private(set) var checking = false
    private(set) var status = ""
    private(set) var blocked = false
    private(set) var pending: [Date] = []
    private(set) var priority: [InboxMessage] = []
    private var checkedCity: Date?
    private var revision = 0
    private var lastMailCheck: Date?
    private var runningInference = false
    private(set) var paused = false
    var enabled: Bool { mail || !city.isEmpty }

    private var weatherDates: [String: Date] {
        get { defaults.dictionary(forKey: "alerts.weatherDates") as? [String: Date] ?? [:] }
        set { defaults.set(newValue, forKey: "alerts.weatherDates") }
    }

    private var decisions: [String: Bool] {
        get { defaults.dictionary(forKey: "alerts.choices") as? [String: Bool] ?? [:] }
        set { defaults.set(newValue, forKey: "alerts.choices") }
    }

    func permission(ask: Bool) async -> Bool {
        var state = await center.notificationSettings().authorizationStatus
        if ask && state == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            state = await center.notificationSettings().authorizationStatus
        }
        blocked = state == .denied
        return [.authorized, .provisional, .ephemeral].contains(state)
    }

    func setWeather(_ value: String) {
        city = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(city, forKey: "alerts.city")
        checkedCity = nil
        weatherDates = [:]
        clear("weather.")
    }

    func resetInbox() {
        decisions = [:]
        priority = []
        defaults.removeObject(forKey: "alerts.sent")
        defaults.removeObject(forKey: "alerts.lastMail")
        lastMailCheck = nil
        clear("mail")
    }

    func setMail(_ enabled: Bool) {
        mail = enabled
        defaults.set(enabled, forKey: "alerts.mail")
        if !mail { resetInbox() }
    }

    private func clear(_ suffix: String) {
        revision += 1
        status = ""
        Task {
            let ids = await center.pendingNotificationRequests().map(\.identifier)
                .filter { $0.hasPrefix(Self.prefix + suffix) }
            center.removePendingNotificationRequests(withIdentifiers: ids)
            let shown = await center.deliveredNotifications().map(\.request.identifier)
                .filter { $0.hasPrefix(Self.prefix + suffix) }
            center.removeDeliveredNotifications(withIdentifiers: shown)
            await updatePending()
        }
        schedule()
    }

    func updatePending() async {
        pending = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(Self.prefix) }
            .compactMap { ($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() }.sorted()
    }

    func schedule() {
        guard enabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    // Refresh can withdraw outdated evidence without running a GPU model in the background.
    func background() async {
        guard enabled else { return }
        schedule()
        let requests = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(Self.prefix) }
        let version = revision
        if mail, requests.contains(where: { $0.identifier == Self.prefix + "mail" }),
           UIApplication.shared.isProtectedDataAvailable, let account = try? NetEaseAccount.stored(),
           let messages = try? await account.inbox(), version == revision, !Task.isCancelled {
            withdrawRead(messages)
        }
        let weather = requests.filter { $0.identifier.hasPrefix(Self.prefix + "weather.") }
        guard !weather.isEmpty, !city.isEmpty, !Task.isCancelled, let report = try? await fetch(city),
              version == revision, !Task.isCancelled else { return }
        let days = Attention.cooling(report, now: Date())
        for request in weather {
            guard let fresh = days.first(where: { request.identifier == Self.prefix + "weather." + $0.date }),
                  let previous = request.content.userInfo["high"] as? Int else { continue }
            if fresh.drop <= 0 || previous != fresh.high {
                center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                weatherDates[fresh.date] = nil
                checkedCity = nil
            }
        }
    }

    func withdrawRead(_ messages: [InboxMessage]) {
        let current = Set(messages.filter(\.unread).map(\.id))
        priority.removeAll { !current.contains($0.id) }
        let sent = defaults.stringArray(forKey: "alerts.sent") ?? []
        if current.isDisjoint(with: sent) {
            center.removePendingNotificationRequests(withIdentifiers: [Self.prefix + "mail"])
            center.removeDeliveredNotifications(withIdentifiers: [Self.prefix + "mail"])
        }
    }

    private func fetch(_ city: String) async throws -> WeatherForecast {
        let place = try await WeatherService.search(city, chinese: Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true)
        return try await WeatherService.forecast(place, includeYesterday: true)
    }

    private func deliver(_ id: String, title: String, body: String, date: Date, high: Int? = nil) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let high { content.userInfo["high"] = high }
        let trigger: UNNotificationTrigger? = date.timeIntervalSinceNow > 1 ?
            UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year,.month,.day,.hour,.minute], from: date), repeats: false) : nil
        let version = revision
        try await center.add(UNNotificationRequest(identifier: Self.prefix + id, content: content, trigger: trigger))
        if version != revision {
            center.removePendingNotificationRequests(withIdentifiers: [Self.prefix + id])
            throw CancellationError()
        }
    }

    func pause(_ scheduler: AssistantScheduler) {
        paused = true
        interrupt(scheduler)
    }

    func interrupt(_ scheduler: AssistantScheduler) {
        revision += 1
        if runningInference, scheduler.work == .attention { scheduler.cancel() }
    }

    func check(_ scheduler: AssistantScheduler, inbox: InboxStore, force: Bool = false) async {
        guard enabled, !checking, scheduler.work == nil, UIApplication.shared.applicationState == .active else { return }
        if force { paused = false }
        guard !paused else { return }
        checking = true
        defer { checking = false }
        let version = revision
        guard await permission(ask: false), version == revision else { return }
        guard scheduler.selected(for: .attention) != nil else {
            status = word("Paused · Requires BotPsy, normal power and temperature.")
            return
        }
        var used = false
        var failed = false
        func verify() throws {
            guard !Task.isCancelled, version == revision, UIApplication.shared.applicationState == .active,
                  scheduler.work == nil else { throw CancellationError() }
        }
        func decide(_ item: Attention.Observation) async throws -> Bool {
            try verify()
            used = true
            runningInference = true
            defer { runningInference = false }
            let reply = try await scheduler.generate(.attention(item), for: .attention)
            try verify()
            guard let result = item.decision(reply) else { throw EngineError.unavailable }
            return result
        }
        defer { if used && scheduler.work == nil { scheduler.release() } }
        status = ""
        if !city.isEmpty, force || checkedCity.map({ Date().timeIntervalSince($0) > 4 * 3600 }) ?? true {
            do {
                let forecast = try await fetch(city)
                try verify()
                let days = Attention.cooling(forecast, now: Date())
                weatherDates = weatherDates.filter { pair in days.contains { $0.date == pair.key } }
                for day in days {
                    let id = "weather." + day.date
                    if Attention.alreadySent(day, scheduled: weatherDates, now: Date()) { continue }
                    // A cooling claim must be true even if the model calls the wrong tool.
                    if try await decide(.forecast(day)), day.drop > 0 {
                        try await deliver(id, title: word("A cooler day in \(city)"),
                            body: word("High of \(day.high)°C, down \(day.drop)°C. Take an extra layer. · Open-Meteo"),
                            date: day.fire, high: day.high)
                        weatherDates[day.date] = day.fire
                    } else {
                        weatherDates[day.date] = nil
                        center.removePendingNotificationRequests(withIdentifiers: [Self.prefix + id])
                    }
                }
                checkedCity = Date()
            } catch is CancellationError { return }
            catch { failed = true }
        }
        if mail {
            guard version == revision, !Task.isCancelled else { return }
            if force || lastMailCheck.map({ Date().timeIntervalSince($0) > 900 }) ?? true {
                inbox.activate()
            }
            await inbox.waitForRefresh()
            do {
                try verify()
                guard inbox.error == nil, inbox.updated != nil else { throw InboxError.connection }
                lastMailCheck = Date()
                let items = inbox.messages
                var choices = decisions.filter { pair in items.contains { $0.id == pair.key } }
                var selected = [InboxMessage]()
                for item in items {
                    guard let title = Attention.subject(item, now: Date()) else { continue }
                    if choices[item.id] == nil {
                        do {
                            choices[item.id] = try await decide(.unread(title))
                            decisions = choices
                        } catch is CancellationError { return }
                        catch { try verify(); failed = true; continue }
                    }
                    if choices[item.id] == true { selected.append(item) }
                }
                try verify()
                guard inbox.messages == items else { return }
                priority = selected
                let sent = Set(defaults.stringArray(forKey: "alerts.sent") ?? [])
                let last = defaults.object(forKey: "alerts.lastMail") as? Date
                let now = Date()
                let hour = Calendar.current.component(.hour, from: now)
                let fire = (8..<21).contains(hour) ? now :
                    Calendar.current.nextDate(after: now, matching: DateComponents(hour: 8, minute: 0), matchingPolicy: .nextTime)!
                if Attention.shouldNotify(selected, notified: sent, last: last, now: fire) {
                    try await deliver("mail", title: word("Important unread mail"),
                        body: word("Your on-device Agent found \(selected.count) messages to review."), date: fire)
                    defaults.set(Array(sent.intersection(items.map(\.id)).union(selected.map(\.id))), forKey: "alerts.sent")
                    defaults.set(fire, forKey: "alerts.lastMail")
                }
            } catch is CancellationError { return }
            catch { failed = true }
        }
        guard revision == version, !Task.isCancelled else { return }
        await updatePending()
        status = failed ? word("Some checks were unavailable. No guess was sent.") : word("Checked on device")
        schedule()
    }
}

struct AgentAlertsView: View {
    @Bindable var alerts: AgentAlerts
    let inbox: InboxStore
    let scheduler: AssistantScheduler
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var city = UserDefaults.standard.string(forKey: "weather.defaultCity") ?? ""
    @State private var selected: InboxMessage?
    @State private var asking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Forecast city", text: $city).disabled(!alerts.city.isEmpty)
                    Toggle("Remind me to layer up", isOn: Binding(get: { !alerts.city.isEmpty }, set: { value in
                        if !value { alerts.setWeather("") }
                        else { enable { alerts.setWeather(city) } }
                    })).disabled(alerts.city.isEmpty && city.trimmingCharacters(in: .whitespaces).isEmpty || asking)
                } footer: {
                    Text("The Agent checks the forecast for this city with Open-Meteo. Morning alerts use 8 AM on this phone. No background location.")
                }

                Section {
                    Toggle("Important unread mail", isOn: Binding(get: { alerts.mail }, set: { value in
                        if !value { alerts.setMail(false) }
                        else { enable { alerts.setMail(true) } }
                    })).disabled(!alerts.mail && inbox.address.isEmpty || asking)
                    if inbox.address.isEmpty { Text("Connect a 163 account first.").foregroundStyle(.secondary) }
                    ForEach(alerts.priority) { item in
                        Button { selected = item } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.subject).lineLimit(2)
                                Text(verbatim: item.sender).font(.caption).foregroundStyle(.secondary)
                            }.privacySensitive()
                        }.disabled(alerts.checking)
                    }
                } footer: {
                    Text("BotPsy reviews unread subjects from the last 48 hours in the latest 20 messages. Notifications show a count only. Quiet hours are 9 PM to 8 AM.")
                }

                Section {
                    if alerts.blocked {
                        Button("Allow notifications in Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                    }
                    if alerts.checking {
                        ProgressView("Checking on device…")
                    } else if !alerts.status.isEmpty {
                        Text(alerts.status).foregroundStyle(.secondary)
                    }
                    if let next = alerts.pending.first {
                        LabeledContent("Next alert") { Text(next, format: .dateTime.month().day().hour().minute()) }
                    }
                    Button("Check now") { Task { await alerts.check(scheduler, inbox: inbox, force: true) } }
                        .disabled(!alerts.enabled || alerts.checking || asking)
                } footer: {
                    Text("Decisions run while the assistant is active and idle. Scheduled alerts can arrive later. Background refresh is best effort. The Agent may miss items.")
                }
            }
            .navigationTitle("Proactive alerts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(item: $selected) { item in InboxDetail(message: item, scheduler: scheduler) }
            .task {
                if !alerts.city.isEmpty { city = alerts.city }
                _ = await alerts.permission(ask: false)
                await alerts.updatePending()
                if alerts.mail && scheduler.work == nil { await alerts.check(scheduler, inbox: inbox) }
            }
        }
    }

    private func enable(_ change: @escaping @MainActor () -> Void) {
        asking = true
        Task {
            let allowed = await alerts.permission(ask: true)
            asking = false
            guard allowed else { return }
            change()
            await alerts.check(scheduler, inbox: inbox)
        }
    }
}
