import ApxelKit
import EventKit

/// EventKit objects stay on this actor. Synchronous queries never occupy the UI thread.
actor AssistantCalendar: MailReminderStore {
    static var canRead: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    private lazy var store = EKEventStore()

    private func authorize(reading: Bool) async throws {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess || (!reading && status == .writeOnly) { return }
        if status == .notDetermined || status == .writeOnly {
            let granted = try await reading ? store.requestFullAccessToEvents() : store.requestWriteOnlyAccessToEvents()
            if granted { return }
        }
        throw ScheduleError.calendarAccess
    }

    func events(in window: DateInterval) async throws -> [AgendaItem] {
        try await authorize(reading: true)
        return try list(window)
    }

    private func list(_ window: DateInterval) throws -> [AgendaItem] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw ScheduleError.calendarAccess }
        let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: nil)
        return store.events(matching: predicate).compactMap { event -> AgendaItem? in
            guard event.status != .canceled, let from = event.startDate, let to = event.endDate, from <= to,
                  from < window.end, to > window.start else { return nil }
            return AgendaItem(id: "\(event.calendarItemIdentifier)-\(from.timeIntervalSince1970)",
                              title: event.title ?? "", interval: DateInterval(start: from, end: to),
                              allDay: event.isAllDay, busy: event.availability != .free,
                              preparation: event.title?.hasPrefix("Meeting prep · ") == true || event.title?.hasPrefix("会前准备 · ") == true)
        }.sorted { $0.interval.start < $1.interval.start }
    }

    func save(_ draft: ScheduleDraft, accepting conflicts: Set<AgendaItem>) async throws -> String? {
        guard draft.valid else { throw ScheduleError.invalidDraft }
        if draft.kind == .reminder {
            guard try await store.requestFullAccessToReminders() else { throw ScheduleError.reminderAccess }
            guard let calendar = store.defaultCalendarForNewReminders() else { throw ScheduleError.noDestination }
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = calendar
            reminder.title = draft.title
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: draft.start)
            reminder.addAlarm(EKAlarm(absoluteDate: draft.start.addingTimeInterval(-Double(draft.alert ?? 0) * 60)))
            try store.save(reminder, commit: true)
            return nil
        }

        try await authorize(reading: draft.requiresFreeTime)
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            let window = DateInterval(start: draft.start, end: draft.end)
            let busy = try list(window).filter { $0.conflicts(with: window) }
            if !busy.isEmpty && (draft.requiresFreeTime || !Set(busy).isSubset(of: conflicts)) {
                throw ScheduleError.conflicts(busy)
            }
        } else if draft.requiresFreeTime || !conflicts.isEmpty {
            throw ScheduleError.calendarAccess
        }
        guard let calendar = store.defaultCalendarForNewEvents else { throw ScheduleError.noDestination }
        if let reference = draft.preparationFor {
            let originalWindow = DateInterval(start: draft.end, duration: 1)
            guard try list(originalWindow).contains(where: { $0.id == reference && $0.interval.start == draft.end && $0.busy }) else {
                throw ScheduleError.staleEvent
            }
        }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = draft.title
        event.location = draft.location
        event.startDate = draft.start
        event.endDate = draft.end
        if let alarm = draft.alert { event.addAlarm(EKAlarm(relativeOffset: -Double(alarm) * 60)) }
        try store.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier
    }

    func saveReminders(_ batch: MailReminderBatch) async throws {
        // Isolate uncommitted changes from all other EventKit work.
        let destination = EKEventStore()
        guard try await destination.requestFullAccessToReminders() else { throw ScheduleError.reminderAccess }
        guard let calendar = destination.defaultCalendarForNewReminders() else { throw ScheduleError.noDestination }
        try Task.checkCancellation()
        if let slot = batch.slot {
            let conflicts = try list(slot).filter { $0.conflicts(with: slot) }
            guard conflicts.isEmpty else { throw ScheduleError.conflicts(conflicts) }
        }
        guard batch.reminders.allSatisfy({ $0.start > Date() }) else { throw ScheduleError.invalidDraft }
        do {
            for draft in batch.reminders {
                let reminder = EKReminder(eventStore: destination)
                reminder.calendar = calendar
                reminder.title = draft.title
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: draft.start)
                reminder.addAlarm(EKAlarm(absoluteDate: draft.start))
                try destination.save(reminder, commit: false)
            }
            try Task.checkCancellation()
            try destination.commit()
        } catch {
            destination.reset()
            throw error
        }
    }

    func addAlarm(to id: String, original: ScheduleDraft, minutes: Int) async throws {
        try await authorize(reading: true)
        guard let event = store.event(withIdentifier: id), event.startDate == original.start,
              event.endDate == original.end, event.title == original.title else { throw ScheduleError.staleEvent }
        let offset = -Double(minutes) * 60
        if event.alarms?.contains(where: { $0.absoluteDate == nil && $0.relativeOffset == offset }) != true {
            event.addAlarm(EKAlarm(relativeOffset: offset))
            try store.save(event, span: .thisEvent, commit: true)
        }
    }
}
