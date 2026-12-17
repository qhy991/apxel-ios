import Foundation
import Observation

public enum ScheduleError: Error, Equatable {
    case calendarAccess, reminderAccess, noDestination, invalidDraft, staleEvent
    case conflicts([AgendaItem])
}

public protocol ScheduleStore: Sendable {
    func events(in window: DateInterval) async throws -> [AgendaItem]
    /// Recheck conflicts immediately before writing. A missing authorization is never an empty result.
    func save(_ draft: ScheduleDraft, accepting conflicts: Set<AgendaItem>) async throws -> String?
    func addAlarm(to id: String, original: ScheduleDraft, minutes: Int) async throws
}

public struct AssistantReceipt: Identifiable, Codable, Sendable {
    public let id: UUID
    public let title: String
    public let date: Date
    public let reminder: Bool
    public var alert: Int?
}

@Observable @MainActor
public final class AssistantSession {
    public enum Output: Equatable {
        case expenses(ExpenseQuery)
        case weather(WeatherQuery)
        case system(SystemRequest)
        case proposed(AssistantAction)
        case preparations(DateInterval, Int, [MeetingPreparation])
        case home, agenda(DateInterval, [AgendaItem]), openings(DateInterval, [DateInterval], Int)
        case review, saved, alarm(Int), mail(MailDraft), inbox, clarify, conversation(String)
    }

    public private(set) var output: Output = .home
    public private(set) var draft: ScheduleDraft?
    public private(set) var running = false
    public private(set) var problem: Error?
    public private(set) var tool: AssistantToolCall.Tool?
    public private(set) var booking: BookingOptions?
    public private(set) var savedInvitation = false
    private var pending: (request: String, calendar: Calendar)?
    public private(set) var planFailed = false
    public private(set) var preparationRequest: AssistantAction?
    public private(set) var receipts: [AssistantReceipt] = []
    private var lastEvent: (id: String, original: ScheduleDraft)?
    private let store: any ScheduleStore
    public private(set) var pendingMailBatch: MailReminderBatch?
    private var savedMailBatches: Set<UUID> = []

    public func openings(for window: MailTimeWindow) async throws -> [Date] {
        guard output == .inbox, !running else { throw ScheduleError.invalidDraft }
        let events = try await store.events(in: window.interval)
        try Task.checkCancellation()
        return window.starts(events: events)
    }

    /// Proposing a batch has no side effects. Only an explicit confirmation of
    /// the exact displayed batch can reach the reminders store.
    public func reviewMailBatch(_ batch: MailReminderBatch?) {
        guard output == .inbox, !running else { return }
        pendingMailBatch = batch
    }

    public func confirmMailBatch(_ batch: MailReminderBatch, now: Date = Date()) async throws {
        guard !running, output == .inbox, pendingMailBatch == batch,
              !savedMailBatches.contains(batch.id),
              batch.reminders.allSatisfy({ $0.valid && $0.start > now }),
              let destination = store as? any MailReminderStore else { throw ScheduleError.invalidDraft }
        running = true
        pendingMailBatch = nil
        defer { running = false }
        try Task.checkCancellation()
        try await destination.saveReminders(batch)
        savedMailBatches.insert(batch.id)
        for draft in batch.reminders.reversed() {
            receipts.insert(AssistantReceipt(id: draft.id, title: draft.title, date: draft.start,
                                             reminder: true, alert: nil), at: 0)
        }
    }

    public init(store: any ScheduleStore) {
        self.store = store
    }

    public func reset() {
        guard !running else { return }
        output = .home
        pendingMailBatch = nil
        draft = nil
        problem = nil
        lastEvent = nil
        preparationRequest = nil
        tool = nil
        pending = nil
        booking = nil
        savedInvitation = false
        planFailed = false
    }

    public func clearHistory() {
        guard !running else { return }
        reset()
        receipts.removeAll()
    }

    public func review(_ proposal: ScheduleDraft) {
        guard !running else { return }
        let editing = draft?.id == proposal.id
        if !editing && proposal.preparationFor == nil { reset() }
        problem = nil
        draft = proposal
        output = .review
    }

    public typealias Resolver = @MainActor (PlannerRequest) async throws -> String

    public func submit(_ text: String, now: Date = Date(), calendar: Calendar = .current,
                       autoRead: Bool = false, resolve: Resolver? = nil) async {
        guard !running else { return }
        if InboxRequest.recognizes(text), MailDraft.addressed(text) == nil {
            reset()
            output = .inbox
            return
        }
        if ExpenseQuery.recognizes(text) {
            reset()
            running = true
            defer { running = false }
            var selection: ExpenseQuery.Tool?
            if let resolve, let reply = try? await resolve(.expense(text)) {
                selection = ExpenseQuery.decode(reply)
            }
            guard !Task.isCancelled else { return }
            output = .expenses(ExpenseQuery(text, selected: selection, now: now, calendar: calendar))
            return
        }
        if let request = SystemRequest.parse(text), MailDraft.addressed(text) == nil {
            reset()
            running = true
            defer { running = false }
            let reply = try? await resolve?(.system(text))
            guard !Task.isCancelled else { return }
            output = .system(request.selecting(reply.flatMap(SystemRequest.decode), for: text))
            return
        }
        let weather = WeatherQuery.direct(text) && MailDraft.addressed(text) == nil
        if weather && resolve == nil {
            reset()
            output = .weather(WeatherQuery(text))
            return
        }
        var slot: DateInterval?
        var minutes = 60
        if case .openings(_, let choices, let length) = output {
            slot = choices.first
            minutes = length
        }
        let planner = AssistantPlanner(calendar: calendar)
        let context = draft ?? lastEvent?.original
        let addressed = MailDraft.addressed(text)
        // Shortcuts have no resolver. A direct change to a displayed draft keeps its identity.
        if let resolve, addressed != nil || !planner.isAdjustment(text, to: context) {
            reset()
            // Keep OCR and pasted text on a single prompt line. Review their date range first.
            let request = text.components(separatedBy: .newlines).joined(separator: " ")
            guard AssistantToolCall.eligible(request) else {
                if let addressed { output = .mail(addressed); return }
                planFailed = true
                output = .clarify
                return
            }
            running = true
            let answer = try? await resolve(.schedule(planner.primaryRequest(request)))
            running = false
            guard !Task.isCancelled else { return }
            let proposal = answer.flatMap { AssistantToolCall.decode($0, request: text) }
            if let addressed {
                if proposal?.tool == .mail { tool = .mail }
                output = .mail(addressed)
                return
            }
            if proposal?.tool == .weather {
                tool = .weather
                output = .weather(WeatherQuery(text))
                return
            }
            // When planning fails, offer the card instead of fabricating a live forecast.
            if weather && (proposal == nil || proposal?.tool == .chat) {
                output = .weather(WeatherQuery(text))
                return
            }
            guard let call = proposal else {
                planFailed = true
                output = .clarify
                return
            }
            let action = planner.plan(text, now: now, slot: slot, slotMinutes: minutes, toolCall: call)
            switch action {
            case .agenda, .availability, .preparation, .reserve:
                tool = call.tool
                if autoRead && request == text && planner.hasDate(text) {
                    await execute(action, text: request, now: now, calendar: calendar, resolve: resolve)
                } else {
                    pending = (request, calendar)
                    output = .proposed(action)
                }
            case .review(let proposal):
                review(proposal)
                if proposal.kind != .reminder || call.tool == .reminder { tool = call.tool }
            case .inbox:
                output = .inbox
            case .clarify:
                planFailed = true
                output = .clarify
            case .mail, .conversation:
                tool = call.tool
                await execute(action, text: text, now: now)
            }
            return
        }
        if let addressed {
            reset()
            output = .mail(addressed)
            return
        }
        let action = planner.plan(text, now: now, draft: context, slot: slot, slotMinutes: minutes)
        if let draft, draft.preparationFor != nil, case .review(let change) = action,
           change.id == draft.id && change.start != draft.start {
            problem = ScheduleError.invalidDraft
            return
        }
        if case .review(let change) = action, let lastEvent, change.id == lastEvent.original.id {
            if let offset = change.alert, change.start == lastEvent.original.start, change.alert != lastEvent.original.alert {
                problem = nil
                output = .alarm(offset)
            } else {
                problem = ScheduleError.invalidDraft
            }
            return
        }
        if case .review(let proposal) = action { review(proposal); return }
        if case .clarify = action, draft != nil { problem = ScheduleError.invalidDraft; return }
        reset()
        await execute(action, text: text, now: now)
    }

    public func acceptProposal(_ expected: AssistantAction, now: Date = Date(), resolve: Resolver? = nil) async {
        guard !running, output == .proposed(expected), let pending else { return }
        await execute(expected, text: pending.request, now: now, calendar: pending.calendar, resolve: resolve)
        if output != .proposed(expected) { self.pending = nil }
    }

    public func refreshPreparations(now: Date = Date()) async {
        guard !running, let preparationRequest else { return }
        reset()
        await execute(preparationRequest, text: "", now: now)
    }

    public func prepare(_ suggestion: MeetingPreparation, title: String) {
        guard !running, case .preparations(_, let minutes, let list) = output,
              suggestion.available, list.contains(suggestion) else { return }
        var proposal = ScheduleDraft(kind: .event, title: title, start: suggestion.window.start, minutes: minutes)
        proposal.requiresFreeTime = true
        proposal.preparationFor = suggestion.id
        review(proposal)
    }

    public func chooseStart(_ start: Date, from options: BookingOptions) {
        guard !running, booking == options, options.starts.contains(start) else { return }
        switch output {
        case .openings:
            draft = options.draft(at: start)
            output = .review
        case .review:
            guard draft?.minutes == options.minutes else { return }
            draft?.start = start
            draft?.needsTime = false
        default: return
        }
        problem = nil
    }

    private func execute(_ action: AssistantAction, text: String, now: Date,
                         calendar: Calendar = .current, resolve: Resolver? = nil) async {
        running = true
        problem = nil
        defer { running = false }
        do {
            switch action {
            case .agenda(let window):
                output = .agenda(window, try await store.events(in: window))
            case .preparation(let day, let minutes):
                preparationRequest = action
                let lookup = DateInterval(start: day.start.addingTimeInterval(-Double(minutes) * 60), end: day.end)
                let events = try await store.events(in: lookup)
                let list = MeetingPreparation.suggestions(day: day, minutes: minutes, events: events, now: now)
                output = .preparations(day, minutes, list)
            case .availability(let window, let minutes), .reserve(let window, let minutes, _, _, _):
                let events = try await store.events(in: window)
                let gaps = AgendaItem.openings(in: window, events: events, minutes: minutes)
                guard !Task.isCancelled else { return }
                guard case .reserve(_, _, let title, let alert, let invitation) = action, !gaps.isEmpty else {
                    output = .openings(window, gaps, minutes)
                    return
                }
                let starts = BookingOptions.candidates(gaps, minutes: minutes)
                guard let early = starts.first, let late = starts.last else { return }
                let choice: BookingOptions.Choice
                if early == late {
                    choice = .only
                } else if let resolve {
                    let prompt = PlannerRequest.booking(text, early: early, late: late, calendar: calendar)
                    let answer = try? await resolve(prompt)
                    guard !Task.isCancelled else { return }
                    choice = answer.map(BookingOptions.decode) ?? .manual
                } else {
                    choice = .manual
                }
                let options = BookingOptions(starts: starts, minutes: minutes, choice: choice,
                                             title: title, alert: alert, invitation: invitation)
                booking = options
                switch choice {
                case .early, .late, .only:
                    draft = options.draft(at: choice == .late ? late : early)
                    output = .review
                case .list, .manual:
                    output = .openings(window, gaps, minutes)
                }
            case .review: break
            case .inbox: output = .inbox
            case .mail(let prompt): output = .mail(MailDraft(request: prompt))
            case .conversation: output = .conversation(text)
            case .clarify: output = .clarify
            }
        } catch { problem = error }
    }

    /// The UI passes back the exact draft it rendered. A stale tap cannot submit a newer draft.
    public func confirm(_ displayed: ScheduleDraft, acceptConflicts: Bool = false) async {
        guard !running, displayed == draft, output == .review else { return }
        guard displayed.valid else { problem = ScheduleError.invalidDraft; return }
        var accepted = Set<AgendaItem>()
        if acceptConflicts && !displayed.requiresFreeTime,
           case .conflicts(let items) = problem as? ScheduleError {
            accepted = Set(items)
        }
        running = true
        problem = nil
        defer { running = false }
        do {
            let id = try await store.save(displayed, accepting: accepted)
            receipts.insert(AssistantReceipt(id: displayed.id, title: displayed.title, date: displayed.start,
                                             reminder: displayed.kind == .reminder, alert: displayed.alert), at: 0)
            savedInvitation = displayed.kind == .event && displayed.invitation
            if let id, displayed.kind == .event { lastEvent = (id, displayed) }
            output = .saved
            draft = nil
        } catch { problem = error }
    }

    public func confirmAlarm(_ minutes: Int) async {
        guard !running, output == .alarm(minutes), let lastEvent else { return }
        running = true
        problem = nil
        defer { running = false }
        do {
            try await store.addAlarm(to: lastEvent.id, original: lastEvent.original, minutes: minutes)
            receipts[0].alert = minutes
            output = .saved
        } catch { problem = error }
    }
}
