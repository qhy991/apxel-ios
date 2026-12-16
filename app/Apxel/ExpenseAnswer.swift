import ApxelKit
import SwiftUI

extension ExpenseQuery.Tool {
    var label: String {
        switch self {
        case .analysis: word("Spending insights")
        case .merchants: word("Top merchants")
        case .weekdays: word("Weekdays and weekends")
        case .recurring: word("Possible recurring charges")
        case .unusual: word("Unusually large payments")
        case .total: word("Recorded spending")
        }
    }
}

private func dates(_ period: DateInterval) -> String {
    let style = Date.FormatStyle.dateTime.year().month().day()
    return period.start.formatted(style) + " – " + period.end.addingTimeInterval(-1).formatted(style)
}

struct ExpenseAnswer: View {
    let query: ExpenseQuery
    let scheduler: AssistantScheduler
    private let tracker = ExpenseTracker.shared

    var body: some View {
        if tracker.error {
            Label("Couldn’t update ledger", systemImage: "exclamationmark.triangle")
        } else if tracker.busy {
            ProgressView("Checking new screenshots…")
        } else if !query.supported {
            Text("Try this month, last month, or the last 3 months.")
        } else {
            let data = ExpenseInsights(book: tracker.book, query: query)
            Panel {
                Text(query.tool.label).font(.headline)
                Text(dates(data.interval)).font(.subheadline).foregroundStyle(.secondary)
                switch query.filter {
                case .category(let category): Label(category.label, systemImage: category.symbol)
                case .merchant(let name): Text("Merchant contains “\(name)”")
                case .coffee: Text("Coffee matches merchant names and may include food.").font(.footnote)
                case nil: EmptyView()
                }
                if query.tool != .recurring && query.tool != .unusual {
                    if data.count == 0 {
                        Text("No matching payments recorded.")
                    } else {
                        Text(yuan(data.total)).font(.system(.largeTitle, design: .rounded, weight: .bold))
                            .minimumScaleFactor(0.6).lineLimit(1)
                        Text("\(data.count) recorded payments").font(.subheadline)
                    }
                }
                Text("Only confirmed entries · Screenshot dates").font(.caption).foregroundStyle(.secondary)
            }
            switch query.tool {
            case .recurring, .unusual:
                ExpenseFlags(data: data, tool: query.tool)
            case .weekdays:
                Panel("Average per day") {
                    daily("Weekdays", data.weekdays)
                    Divider()
                    daily("Weekends", data.weekends)
                    Text("Includes days with no recorded payments. Weekends follow your calendar.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .analysis:
                if data.count > 0 { SpendingHighlights(data: data, scheduler: scheduler) }
                if !data.recurring.isEmpty || !data.unusual.isEmpty { ExpenseFlags(data: data, tool: nil) }
            case .merchants, .total:
                if data.count > 0 {
                    Panel("Top merchants") {
                        ForEach(data.merchants.prefix(5)) { item in
                            HStack {
                                Text(item.id)
                                Spacer()
                                Text(yuan(item.cents)).fontWeight(.medium).monospacedDigit()
                            }
                            ProgressView(value: Double(item.cents) / Double(data.total)).tint(.teal)
                        }
                        Text("Ranking excludes unnamed merchants.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        Button("Open monthly report") { MonthlyReports.shared.open(query.interval.end.addingTimeInterval(-1)) }
            .buttonStyle(.bordered)
    }

    private func daily(_ label: LocalizedStringKey, _ day: ExpenseInsights.Daily) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                Spacer()
                Text(day.average.map(yuan) ?? "—").fontWeight(.semibold).monospacedDigit()
            }
            Text("\(day.days) days · \(yuan(day.cents)) in total").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SpendingHighlights: View {
    let data: ExpenseInsights
    let scheduler: AssistantScheduler
    @AppStorage("assistant.agentEnabled") private var enabled = true
    @State private var choice: (prompt: String, focus: ExpenseInsights.Focus)?

    var body: some View {
        let prompt = data.focusPrompt
        let selected = enabled && choice?.prompt == prompt ? choice?.focus : nil
        let ordered = selected.map { first in [first] + data.facts.filter { $0 != first } } ?? data.facts
        Panel {
            HStack {
                Label("Spending insights", systemImage: "chart.line.uptrend.xyaxis").font(.headline)
                Spacer()
                if selected != nil {
                    Label("AI pick", systemImage: "sparkles").font(.caption).foregroundStyle(Color.apxel)
                }
            }
            ForEach(ordered, id: \.self) { fact in
                if fact != ordered.first { Divider() }
                observation(fact)
                    .font(fact == ordered.first ? .subheadline.weight(.semibold) : .subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if data.delta == nil {
                Text("No prior spending to compare").font(.caption).foregroundStyle(.secondary)
            } else if data.delta == 0 {
                Text("Spending was unchanged in comparable periods.").font(.caption)
            }
            if data.delta != nil {
                Text(dates(data.comparable) + "\n" + dates(data.previous))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .task(id: prompt) {
            guard enabled, data.facts.count > 1, scheduler.selected(for: .planning) != nil,
                  scheduler.work == nil, choice?.prompt != prompt else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                let answer = try await scheduler.generate(prompt, for: .planning)
                if !Task.isCancelled, let focus = data.focus(answer) { choice = (prompt, focus) }
            } catch { /* The complete deterministic report remains available. */ }
        }
    }

    @ViewBuilder private func observation(_ fact: ExpenseInsights.Focus) -> some View {
        switch fact {
        case .change:
            if let delta = data.delta, let driver = data.driver {
                let amount = yuan(abs(delta)), change = yuan(abs(driver.cents))
                if delta > 0 {
                    Text("Spending rose by \(amount). \(driver.category.label) had the largest increase at \(change).")
                } else {
                    Text("Spending fell by \(amount). \(driver.category.label) had the largest decrease at \(change).")
                }
            }
        case .category:
            if let top = data.leading {
                Text("\(top.category.label) led at \(yuan(top.cents)), \(share(top.cents)) of spending.")
            }
        case .merchant:
            if let item = data.merchants.first {
                Text("\(item.id) accounted for \(share(item.cents)) across \(item.count) payments.")
            }
        case .unusual:
            Text("\(data.unusual.count) unusually large payments worth checking.")
        case .recurring:
            Text("\(data.recurring.count) possible recurring charges to review.")
        }
    }

    private func share(_ cents: Int) -> String {
        (Double(cents) / Double(data.total)).formatted(.percent.precision(.fractionLength(0...1)))
    }
}

struct ExpenseFlags: View {
    let data: ExpenseInsights
    let tool: ExpenseQuery.Tool?

    var body: some View {
        if tool == .unusual || (tool == nil && !data.unusual.isEmpty) {
            Panel("Unusually large payments") {
                Text("At least 3× the median of 5–20 earlier payments in the same category, looking back three months from the start of the report.")
                    .font(.caption).foregroundStyle(.secondary)
                if data.unusual.isEmpty { Text("No matching payments recorded.") }
                ForEach(data.unusual) { item in
                    payment(item.entry)
                    Text("Category median \(yuan(item.median))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if tool == .recurring || (tool == nil && !data.recurring.isEmpty) {
            Panel("Possible recurring charges") {
                Text("Same merchant and amount once a month for three consecutive months, within three days. Check the subscription with the merchant.")
                    .font(.caption).foregroundStyle(.secondary)
                if data.recurring.isEmpty { Text("No matching payments recorded.") }
                ForEach(data.recurring) { entry in payment(entry) }
            }
        }
    }

    private func payment(_ entry: Expense) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.merchant.isEmpty ? entry.category.label : entry.merchant)
                Text(entry.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(yuan(entry.cents)).fontWeight(.semibold).monospacedDigit()
        }
    }
}
