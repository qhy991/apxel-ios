import ApxelKit
import SwiftUI

struct AssistantProposalView: View {
    let session: AssistantSession
    let action: AssistantAction
    let approve: () -> Void

    var body: some View {
        Panel("Check this plan") {
            switch action {
            case .agenda(let window):
                Label("Show events", systemImage: "calendar")
                period(window)
            case .preparation(let window, let minutes):
                Label("Meeting prep", systemImage: "clock.badge.checkmark")
                period(window)
                Text("\(minutes) min before")
            case .availability(let window, let minutes):
                Label("Find free time", systemImage: "clock")
                period(window)
                Text("Duration · \(minutes) min")
            case .reserve(let window, let minutes, let title, _, _):
                Label(title, systemImage: "calendar.badge.plus").font(.headline)
                period(window)
                Text("Find \(minutes) min. Only candidate times go to the on-device model.")
            default: EmptyView()
            }
            Text("Only the requested time range will be read. Event details stay out of the model.")
                .foregroundStyle(.secondary).font(.footnote)
            HStack {
                Button("Cancel") { session.reset() }.buttonStyle(.bordered)
                Button("Check calendars", action: approve).buttonStyle(.borderedProminent)
            }.disabled(session.running)
        }
    }

    private func period(_ window: DateInterval) -> some View {
        Text(window.start.formatted(date: .abbreviated, time: .shortened) + " – " + window.end.formatted(date: .abbreviated, time: .shortened))
            .font(.subheadline).foregroundStyle(.secondary)
    }
}

struct BookingChoicesView: View {
    let session: AssistantSession
    let options: BookingOptions

    private var summary: String {
        switch options.choice {
        case .early: word("Agent suggested the earliest start")
        case .late: word("Agent suggested the latest start")
        case .only: word("One time fits")
        case .list: word("Choose a start time")
        case .manual: word("Couldn’t select a time. Choose one below.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(summary, systemImage: "clock.badge.checkmark").font(.subheadline.weight(.medium))
            if options.starts.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(options.starts, id: \.self) { start in
                            let selected = session.draft?.start == start
                            Button {
                                session.chooseStart(start, from: options)
                            } label: {
                                Text(start.formatted(date: .omitted, time: .shortened))
                                    .monospacedDigit().font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 14).frame(minHeight: 44)
                                    .foregroundStyle(selected ? Color.white : Color.apxel)
                                    .background(selected ? Color.apxel : Color.apxel.opacity(0.09), in: Capsule())
                            }.accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
            }
        }.disabled(session.running)
    }
}

struct MeetingPreparationView: View {
    let session: AssistantSession
    let day: DateInterval
    let minutes: Int
    let list: [MeetingPreparation]

    var body: some View {
        VStack(spacing: 12) {
            Panel {
                Label("Meeting prep", systemImage: "clock.badge.checkmark").font(.headline)
                Text(day.start.formatted(date: .complete, time: .omitted))
                if list.isEmpty {
                    Text("No upcoming busy events with a start time in this range.")
                } else {
                    let available = list.filter(\.available).count
                    Text("\(available) of \(list.count) events have \(minutes) min free beforehand.")
                }
                Text("Includes timed busy events. Each block needs your confirmation.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(list) { row in
                Panel {
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.meeting.title).font(.headline)
                        Spacer()
                        Text(row.meeting.interval.start, style: .time)
                            .font(.headline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Label(row.window.start.formatted(date: .omitted, time: .shortened) + " – " + row.window.end.formatted(date: .omitted, time: .shortened), systemImage: "clock")
                        .foregroundStyle(row.available ? Color.apxel : Color.secondary)
                    if row.reserved {
                        Label("Already reserved", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.green)
                    } else if row.tooLate {
                        Text("This preparation window has already started.").font(.subheadline)
                    } else if row.available {
                        Button("Review preparation block") {
                            session.prepare(row, title: word("Meeting prep") + " · " + row.meeting.title)
                        }.buttonStyle(.bordered)
                    } else {
                        Label("Time conflict", systemImage: "exclamationmark.triangle")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.orange)
                        ForEach(row.conflicts) { conflict in
                            Text(conflict.title).font(.subheadline)
                        }
                    }
                }
            }
        }
    }
}
