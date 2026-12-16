import ApxelKit
import Charts
import SwiftUI

private extension Expense.Category {
    var tint: Color {
        switch self {
        case .dining: .teal
        case .travel: .indigo
        case .shopping: .orange
        case .health: .pink
        case .bills: .cyan
        case .other: .gray
        }
    }
}

struct ExpenseCharts: View {
    let report: ExpenseReport
    let insights: ExpenseInsights
    let scheduler: AssistantScheduler
    let select: (Expense.Category?) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summary
                if report.posted.isEmpty {
                    ContentUnavailableView("No recorded expenses", systemImage: "chart.bar",
                                           description: Text("Charts update automatically when expenses are recorded."))
                        .padding(.vertical, 24)
                } else {
                    SpendingHighlights(data: insights, scheduler: scheduler)
                    DailySpending(report: report)
                    if !insights.unusual.isEmpty || !insights.recurring.isEmpty {
                        ExpenseFlags(data: insights, tool: nil)
                    }
                    categories
                    if let largest = report.largest {
                        VStack(alignment: .leading, spacing: 14) {
                            Label("Largest expense", systemImage: "arrow.up.right.circle").font(.headline)
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(largest.merchant.isEmpty ? largest.category.label : largest.merchant)
                                    Text(largest.date.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(yuan(largest.cents)).font(.headline).monospacedDigit()
                            }
                            Divider()
                            Button("View transactions") { select(nil) }
                        }.reportCard()
                    }
                }
                Text("Based on recorded expenses only. Dates use screenshot time.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(16)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { select(nil) } label: {
                HStack {
                    Text("Recorded spending").font(.subheadline.weight(.medium))
                    Spacer()
                    Image(systemName: "arrow.up.right")
                }
            }.buttonStyle(.plain)
            Text(yuan(report.total)).font(.system(size: 37, weight: .bold, design: .rounded))
                .monospacedDigit().minimumScaleFactor(0.52).lineLimit(1)
            if let change = report.change {
                let delta = change.formatted(.percent.precision(.fractionLength(1)).sign(strategy: .always()))
                if let days = report.comparedDays {
                    Text("\(delta) vs. last month · first \(days) days").font(.footnote)
                } else {
                    Text("\(delta) vs. previous month").font(.footnote)
                }
            } else if report.total > 0 {
                Text("No prior spending to compare").font(.caption).foregroundStyle(.white.opacity(0.84))
            }
            Divider().overlay(.white.opacity(0.35))
            HStack(alignment: .top) {
                metric("Payments", report.posted.count.formatted())
                metric("Per payment", yuan(report.average))
            }
            if !report.pending.isEmpty {
                Button { select(nil) } label: {
                    Label("\(report.pending.count) pending · excluded", systemImage: "exclamationmark.circle")
                        .font(.caption.weight(.medium)).underline()
                }.buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white).padding(20)
        .background(LinearGradient(colors: [Color(red: 0.05, green: 0.23, blue: 0.29),
                                              Color(red: 0.02, green: 0.41, blue: 0.42)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22))
    }

    private func metric(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.white.opacity(0.84))
            Text(value).font(.headline).lineLimit(1).minimumScaleFactor(0.6)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var categories: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Spending by category").font(.headline)
            if let lead = report.categories.first {
                HStack(spacing: 20) {
                    Chart(report.categories) { group in
                        SectorMark(angle: .value("CNY", group.cents), innerRadius: .ratio(0.69), angularInset: 1.2)
                            .cornerRadius(4).foregroundStyle(group.id.tint)
                            .accessibilityLabel(group.id.label).accessibilityValue(yuan(group.cents))
                    }.frame(width: 116, height: 116)
                        .overlay { Image(systemName: lead.id.symbol).font(.title).foregroundStyle(lead.id.tint) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Largest category").font(.caption).foregroundStyle(.secondary)
                        Text(lead.id.label).font(.headline)
                        Text(share(lead)).font(.title.bold()).monospacedDigit()
                    }
                }
            }
            ForEach(report.categories) { group in
                Button { select(group.id) } label: {
                    HStack(spacing: 8) {
                        Circle().fill(group.id.tint).frame(width: 9, height: 9)
                        Text(group.id.label)
                        Text(share(group)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(yuan(group.cents)).monospacedDigit().fontWeight(.medium)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }.font(.subheadline).frame(minHeight: 32).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.reportCard()
    }

    private func share(_ group: ExpenseReport.Group) -> String {
        (Double(group.cents) / Double(report.total)).formatted(.percent.precision(.fractionLength(0...1)))
    }
}

private struct DailySpending: View {
    let report: ExpenseReport
    @State private var selection: Double?

    private var selected: ExpenseReport.Day? {
        guard let selection else { return nil }
        return report.days.first { $0.id == Int(selection.rounded()) }
    }

    var body: some View {
        let day = selected ?? report.peak
        VStack(alignment: .leading, spacing: 12) {
            Text("Daily spending").font(.headline)
            if let day {
                HStack {
                    if selected == nil { Text("Peak day").foregroundStyle(.secondary) }
                    Text("Day \(day.id)")
                    Spacer()
                    Text(yuan(day.cents)).monospacedDigit().fontWeight(.semibold)
                }.font(.subheadline)
            }
            Chart(report.days) { item in
                BarMark(x: .value("Day", Double(item.id)), y: .value("CNY", Double(item.cents) / 100),
                        width: .fixed(6))
                    .cornerRadius(3)
                    .foregroundStyle(item.id == day?.id ? Color.teal : Color.teal.opacity(0.46))
                    .accessibilityLabel(word("Day \(item.id)")).accessibilityValue(yuan(item.cents))
            }
            .chartXScale(domain: 0.5...(Double(report.days.count) + 0.5))
            .chartXAxis {
                AxisMarks(values: [1, 7, 14, 21, 28]) { value in
                    AxisValueLabel { if let number = value.as(Double.self) { Text("\(Int(number))") } }
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
            .chartXSelection(value: $selection)
            .frame(height: 145)
            Text("Touch the chart to inspect a day.").font(.caption).foregroundStyle(.secondary)
        }.reportCard()
    }
}

private extension View {
    func reportCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}
