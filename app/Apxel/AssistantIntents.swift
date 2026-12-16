import AppIntents
import ApxelKit
import EventKit

/// These two read-only shortcuts require an unlocked device. Permission prompts belong in the app.
private func calendarSummary(freeTime: Bool) async throws -> String {
    guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
        return word("Open Apxel and allow full calendar access from Today’s agenda first.")
    }
    let now = Date()
    let calendar = Calendar.current
    let store = AssistantCalendar()
    func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
    if freeTime {
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
              let start = calendar.date(bySettingHour: 13, minute: 0, second: 0, of: tomorrow),
              let end = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: tomorrow)
        else { throw ScheduleError.invalidDraft }
        let window = DateInterval(start: start, end: end)
        let events = try await store.events(in: window)
        let gaps = AgendaItem.openings(in: window, events: events, minutes: 60)
        return gaps.isEmpty ? word("No free hour tomorrow afternoon.") :
            gaps.map { time($0.start) + " – " + time($0.end) }.joined(separator: "\n")
    }
    guard let window = calendar.dateInterval(of: .day, for: now) else { throw ScheduleError.invalidDraft }
    let events = try await store.events(in: window)
    return events.isEmpty ? word("No events today.") : events.map { item in
        let start = item.allDay ? word("All day") :
            (item.interval.start < window.start ? word("Ongoing") : time(item.interval.start))
        return start + " · " + item.title
    }.joined(separator: "\n")
}

struct TodayAgendaIntent: AppIntent {
    static var title: LocalizedStringResource { "Today’s agenda" }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = try await calendarSummary(freeTime: false)
        return .result(value: summary, dialog: "\(summary)")
    }
}

struct TomorrowOpeningsIntent: AppIntent {
    static var title: LocalizedStringResource { "Find a free hour tomorrow afternoon" }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = try await calendarSummary(freeTime: true)
        return .result(value: summary, dialog: "\(summary)")
    }
}

struct AssistantShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TodayAgendaIntent(), phrases: ["Show my day in \(.applicationName)"],
                    shortTitle: "Today’s agenda", systemImageName: "calendar")
        AppShortcut(intent: TomorrowOpeningsIntent(), phrases: ["Find free time in \(.applicationName)"],
                    shortTitle: "Find free time", systemImageName: "clock")
    }
}
