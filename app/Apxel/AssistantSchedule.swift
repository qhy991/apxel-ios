import ApxelKit
import EventKit
import SwiftUI

struct AssistantSchedule: View {
    let session: AssistantSession
    let draft: ScheduleDraft

    private func field<T>(_ keyPath: WritableKeyPath<ScheduleDraft, T>) -> Binding<T> {
        Binding(get: { (session.draft ?? draft)[keyPath: keyPath] }, set: { value in
            guard var proposal = session.draft else { return }
            proposal[keyPath: keyPath] = value
            if keyPath == \ScheduleDraft.start { proposal.needsTime = false }
            session.review(proposal)
        })
    }

    private var conflict: Bool {
        if case .conflicts = session.problem as? ScheduleError { return true }
        return false
    }

    var body: some View {
        Panel {
            Label(draft.kind == .event ? word("New event") : word("New reminder"),
                  systemImage: draft.kind == .event ? "calendar.badge.plus" : "checklist")
                .font(.headline).foregroundStyle(Color.apxel)
            TextField("Title", text: field(\.title), axis: .vertical).font(.title3.weight(.medium))
                .disabled(draft.preparationFor != nil)
            if draft.kind == .event {
                TextField("Location (optional)", text: field(\.location))
            }
            Divider()
            if draft.preparationFor != nil {
                Text("This block ends when the meeting starts.").font(.footnote).foregroundStyle(.secondary)
            }
            DatePicker("Starts", selection: field(\.start), displayedComponents: [.date, .hourAndMinute]).disabled(draft.preparationFor != nil)
            if draft.needsTime {
                Button("Use the displayed time") { session.review(confirmedTime) }
                    .buttonStyle(.bordered)
                Text("Choose or confirm a time before saving.").font(.footnote)
            } else if draft.start < Date() {
                Label("This time is in the past.", systemImage: "clock.badge.exclamationmark")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if draft.kind == .event {
                Stepper(value: field(\.minutes), in: 1...1440, step: 5) {
                    Text("Duration · \(draft.minutes) min")
                }.disabled(draft.preparationFor != nil)
                HStack {
                    Text("Ends")
                    Spacer()
                    Text(draft.end.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }
            Picker("Alert", selection: field(\.alert)) {
                if draft.kind == .event { Text("No alert").tag(nil as Int?) }
                else { Text("When due").tag(nil as Int?) }
                ForEach(Set([5, 10, 15, 30, 60, draft.alert ?? 15]).sorted(), id: \.self) { minutes in
                    Text("\(minutes) min before").tag(Optional(minutes))
                }
            }.pickerStyle(.menu)
            if draft.kind == .event {
                if draft.invitation {
                    Label("Invitation draft available after saving. You choose the recipient and send.", systemImage: "envelope")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Only save if free", isOn: field(\.requiresFreeTime)).disabled(draft.preparationFor != nil)
                if EKEventStore.authorizationStatus(for: .event) == .fullAccess || draft.requiresFreeTime {
                    Text("Checks all calendars before saving to your default calendar.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Saves to your default calendar without checking conflicts. Enable “Only save if free” to check.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if case .conflicts(let events) = session.problem as? ScheduleError {
                Label("Time conflict", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                ForEach(events) { item in Text(item.title).font(.subheadline) }
            }
            Button {
                let accept = conflict
                Task { await session.confirm(draft, acceptConflicts: accept) }
            } label: {
                Text(conflict && !draft.requiresFreeTime ? word("Save despite conflict") :
                        (draft.kind == .event ? word("Add to Calendar") : word("Save reminder")))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(!draft.valid || (conflict && draft.requiresFreeTime))
        }.disabled(session.running)
    }

    private var confirmedTime: ScheduleDraft {
        var proposal = draft
        proposal.needsTime = false
        return proposal
    }
}

struct ReceiptRow: View {
    let receipt: AssistantReceipt
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 5) {
                Text(receipt.title).font(.headline)
                Text(receipt.date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                if let alert = receipt.alert { Text("\(alert) min before").font(.footnote) }
            }
        } icon: {
            Image(systemName: receipt.reminder ? "checklist" : "calendar").foregroundStyle(Color.apxel)
        }
    }
}
