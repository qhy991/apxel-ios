import ApxelKit
import SwiftUI

func yuan(_ cents: Int) -> String {
    (Decimal(cents) / 100).formatted(.currency(code: "CNY").precision(.fractionLength(2)))
}

extension Expense.Category {
    var label: String {
        switch self {
        case .dining: word("Food & drink")
        case .travel: word("Transport & travel")
        case .shopping: word("Shopping")
        case .health: word("Healthcare")
        case .bills: word("Bills")
        case .other: word("Other")
        }
    }

    var symbol: String {
        switch self {
        case .dining: "fork.knife"
        case .travel: "tram"
        case .shopping: "bag"
        case .health: "cross.case"
        case .bills: "bolt"
        case .other: "creditcard"
        }
    }
}

private extension ReceiptStatus {
    var description: String {
        switch self {
        case .logged: word("Expense recorded")
        case .pending: word("Needs review · not counted")
        case .duplicate: word("Already recorded")
        case .noText: word("No text detected in screenshot")
        case .noPayment: word("No payment detected")
        case .missingStatus: word("Amount found without payment confirmation")
        case .unclearStatus: word("Couldn’t confirm payment status")
        case .noAmount: word("Couldn’t identify the amount")
        case .excluded: word("Not a completed CNY expense")
        }
    }
}

struct ExpenseCard: View {
    let tracker = ExpenseTracker.shared

    var body: some View {
        Button { MonthlyReports.shared.open(Date()) } label: {
            HStack(spacing: 14) {
                Image(systemName: "wallet.bifold.fill").font(.title2).foregroundStyle(.teal)
                    .frame(width: 44, height: 44).background(.teal.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text("Auto expenses · Reports").font(.headline).foregroundStyle(.primary)
                    if tracker.error { Text("Couldn’t update ledger").foregroundStyle(.orange) }
                    else if !tracker.enabled { Text("Paused") }
                    else if tracker.access == .notDetermined { Text("Set up automatic expenses") }
                    else if !tracker.readable { Text("Photos access needed") }
                    else if tracker.access == .limited { Text("Limited Photos access") }
                    else if tracker.busy { Text("Checking new screenshots…") }
                    else if let status = tracker.book.lastStatus, let date = tracker.book.lastScreenshot,
                            Calendar.current.isDateInToday(date) {
                        Text(status.description)
                    } else { Text("Screenshot after paying to log it") }
                }.font(.caption).foregroundStyle(.secondary)
                Spacer()
                if tracker.readable && tracker.enabled, let day = Calendar.current.dateInterval(of: .day, for: Date()) {
                    VStack(alignment: .trailing) {
                        Text("Today").font(.caption).foregroundStyle(.secondary)
                        Text(yuan(tracker.book.total(in: day))).font(.headline).monospacedDigit()
                    }
                }
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
            }
            .padding(14).contentShape(Rectangle()).multilineTextAlignment(.leading)
        }.buttonStyle(.plain)
    }
}

struct ExpenseView: View {
    let tracker: ExpenseTracker
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var editing: Expense?

    let reports: MonthlyReports
    let scheduler: AssistantScheduler
    @State private var page = 0
    @State private var filter: Expense.Category?

    var body: some View {
        let report = ExpenseReport(book: tracker.book, date: reports.month)
        NavigationStack {
            VStack(spacing: 0) {
                if tracker.enabled && tracker.access == .notDetermined && page != 2 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Save a payment screenshot after you pay. Apxel checks new screenshots on this iPhone.")
                            .font(.subheadline)
                        enablePhotos
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16).background(Color.apxel.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                    .padding(.horizontal, 16).padding(.bottom, 8)
                }
                Picker("Expense view", selection: $page) {
                    Text("Report").tag(0)
                    Text("Transactions").tag(1)
                    Text("Settings").tag(2)
                }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.top, 6)
                if page == 2 {
                    settings
                } else {
                    HStack {
                        Button { reports.month = ExpenseReport.previousMonth(for: report.month.start) } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }.accessibilityLabel("Previous month")
                        Spacer()
                        Button { reports.month = Date() } label: {
                            Text(report.month.start.formatted(.dateTime.year().month(.wide)))
                                .font(.headline).foregroundStyle(Color.primary)
                        }.accessibilityHint("Return to this month")
                        Spacer()
                        Button { reports.month = report.month.end } label: {
                            Image(systemName: "chevron.right").frame(width: 44, height: 44)
                        }.disabled(report.current).accessibilityLabel("Next month")
                    }.padding(.horizontal).padding(.top, 5)
                    if page == 0 {
                        ExpenseCharts(report: report, insights: ExpenseInsights(book: tracker.book, report: report), scheduler: scheduler) { category in
                            filter = category
                            page = 1
                        }.id(report.month.start)
                    } else {
                        transactions(report)
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Auto expenses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(item: $editing) { entry in ExpenseEditor(tracker: tracker, entry: entry) }
            .onChange(of: reports.opened) { page = 0; filter = nil }
            .onChange(of: reports.month) { filter = nil }
            .task { await reports.sync(ask: tracker.book.entries.contains { !$0.pending }) }
        }
    }

    private func transactions(_ report: ExpenseReport) -> some View {
        let posted = report.posted.filter { filter == nil || $0.category == filter }
        return List {
            if let filter {
                Button { self.filter = nil } label: { Label(filter.label, systemImage: "xmark.circle.fill") }
            } else if !report.pending.isEmpty {
                Section("Needs review · excluded from totals") { rows(report.pending) }
            }
            Section("Recorded expenses") {
                if posted.isEmpty { Text("No expenses yet").foregroundStyle(.secondary) }
                rows(posted)
            }
        }
    }

    private var enablePhotos: some View {
        Button("Enable screenshot tracking") { Task { await tracker.refresh(ask: true) } }
            .buttonStyle(.borderedProminent).disabled(tracker.busy)
    }

    private var settings: some View {
        List {
            Section {
                Toggle("Monthly spending report", isOn: Binding(get: { reports.enabled }, set: reports.setEnabled))
                    .disabled(reports.updating)
                if reports.blocked {
                    Button("Allow notifications in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                } else if reports.failed {
                    Button("Retry scheduling") { Task { await reports.sync(ask: true) } }
                } else if let next = reports.next {
                    LabeledContent("Next alert", value: next.formatted(date: .abbreviated, time: .shortened))
                }
            } footer: {
                Text("On the 1st at 9 AM, tap the notification to open last month’s report. Amounts stay out of notifications.")
            }
            Section {
                Toggle("Auto expenses", isOn: Binding(get: { tracker.enabled }, set: tracker.setEnabled))
                    .disabled(tracker.busy)
                if tracker.enabled && tracker.access == .notDetermined {
                    enablePhotos
                } else if tracker.enabled && tracker.access != .authorized {
                    Button("Allow full Photos access in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                if tracker.busy { ProgressView("Checking new screenshots…") }
                if let status = tracker.book.lastStatus, let date = tracker.book.lastScreenshot {
                    LabeledContent("Last screenshot", value: date.formatted(date: .abbreviated, time: .shortened))
                    Label(status.description, systemImage: status == .logged ? "checkmark.circle" : "info.circle")
                        .font(.subheadline)
                }
                if tracker.error { Text("Couldn’t update ledger").foregroundStyle(.orange) }
            } footer: {
                Text("New local screenshots are checked on device when active and during available background refreshes. Only CNY expenses are supported. Dates use screenshot time. No images or full OCR text are saved in the ledger.")
            }
        }
    }

    private func rows(_ entries: [Expense]) -> some View {
        ForEach(entries) { entry in
            Button { editing = entry } label: {
                HStack {
                    Image(systemName: entry.category.symbol).frame(width: 28).foregroundStyle(.teal)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.merchant.isEmpty ? word("Payment") : entry.merchant).lineLimit(1)
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(yuan(entry.cents)).monospacedDigit()
                }
            }.buttonStyle(.plain)
        }
    }
}

private struct ExpenseEditor: View {
    let tracker: ExpenseTracker
    @State var entry: Expense
    @State private var amount = ""
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss

    private var cents: Int? {
        guard amount.range(of: #"^[0-9]{1,6}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), value > 0 else { return nil }
        return NSDecimalNumber(decimal: value * 100).intValue
    }

    var body: some View {
        NavigationStack {
            Form {
                Text(entry.merchant.isEmpty ? word("Payment") : entry.merchant)
                TextField("Amount in CNY", text: $amount).keyboardType(.decimalPad)
                Picker("Category", selection: $entry.category) {
                    ForEach(Expense.Category.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Button("Save expense") {
                    guard let cents else { return }
                    entry.cents = cents
                    entry.pending = false
                    commit()
                }.disabled(cents == nil)
                Button("Delete expense", role: .destructive) { deleting = true }
                    .confirmationDialog("Delete expense?", isPresented: $deleting) {
                        Button("Delete expense", role: .destructive) { commit(delete: true) }
                    }
                if tracker.error { Text("Couldn’t update ledger").foregroundStyle(.orange) }
            }
            .disabled(tracker.busy)
            .navigationTitle("Edit expense")
            .toolbar { Button("Cancel") { dismiss() } }
            .onAppear { amount = String(format: "%.2f", Double(entry.cents) / 100) }
        }
    }

    private func commit(delete: Bool = false) {
        Task {
            await tracker.change(entry, delete: delete)
            if !tracker.error { dismiss() }
        }
    }
}
