import Foundation

/// A read-only projection. No OCR text, identifiers or merchant names go into a model prompt.
public struct ExpenseInsights: Sendable {
    public struct Merchant: Identifiable, Sendable {
        public let id: String
        public let cents: Int
        public let count: Int
    }

    public struct Daily: Sendable {
        public fileprivate(set) var days = 0
        public fileprivate(set) var cents = 0
        public var average: Int? { days > 0 ? (cents + days / 2) / days : nil }
    }

    public struct Outlier: Identifiable, Sendable {
        public let entry: Expense
        public let median: Int
        public var id: UUID { entry.id }
    }

    public let interval: DateInterval
    public let previous: DateInterval
    public let comparable: DateInterval
    public let count: Int
    public let total: Int
    public let delta: Int?
    public let driver: (category: Expense.Category, cents: Int)?
    public let leading: (category: Expense.Category, cents: Int)?
    public let merchants: [Merchant]
    public let weekends: Daily
    public let weekdays: Daily
    public let unusual: [Outlier]
    public let recurring: [Expense]

    public init(book: ExpenseBook, report: ExpenseReport, calendar: Calendar = .current) {
        self.init(book: book, interval: report.elapsed, comparable: report.comparable,
                  previous: report.previous, filter: nil, calendar: calendar)
    }

    public init(book: ExpenseBook, query: ExpenseQuery, calendar: Calendar = .current) {
        let interval = query.interval
        let current: DateInterval
        let prior: DateInterval
        if query.monthly {
            let report = ExpenseReport(book: book, date: interval.start,
                                       now: interval.end.addingTimeInterval(-1), calendar: calendar)
            current = report.comparable
            prior = report.previous
        } else {
            let days = calendar.dateComponents([.day], from: interval.start, to: interval.end).day!
            current = interval
            prior = DateInterval(start: calendar.date(byAdding: .day, value: -days, to: interval.start)!,
                                 end: interval.start)
        }
        self.init(book: book, interval: interval, comparable: current, previous: prior,
                  filter: query.filter, calendar: calendar)
    }

    private init(book: ExpenseBook, interval: DateInterval, comparable: DateInterval,
                 previous: DateInterval, filter: ExpenseQuery.Filter?, calendar: Calendar) {
        self.interval = interval
        self.comparable = comparable
        self.previous = previous
        let first = calendar.dateInterval(of: .month, for: interval.start)!.start
        let history = calendar.date(byAdding: .month, value: -3, to: first)!
        let entries = book.entries.filter {
            !$0.pending && $0.date >= min(history, previous.start) && $0.date < interval.end
        }.sorted { $0.date < $1.date }

        var changes = [Expense.Category: Int]()
        var totals = [Expense.Category: Int]()
        var prior = 0
        var weekend = Daily(), weekday = Daily()
        var day = interval.start
        while day < interval.end {
            if calendar.isDateInWeekend(day) { weekend.days += 1 } else { weekday.days += 1 }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }

        var samples = [Expense.Category: [Int]]()
        var outliers = [Outlier]()
        var matched = [Expense]()
        var byMonth = [Series: [Date: [Expense]]]()
        for entry in entries {
            let kind = entry.category
            let cents = entry.cents
            let inScope = filter?.includes(entry) ?? true
            let selected = inScope && entry.date >= interval.start
            if inScope && entry.date >= previous.start && entry.date < previous.end {
                prior += cents
                changes[kind, default: 0] -= cents
            }
            if entry.date >= history {
                if selected, let amounts = samples[kind], amounts.count >= 5 {
                    let sorted = amounts.sorted()
                    let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2] + 1) / 2
                    if cents >= 3 * median { outliers.append(Outlier(entry: entry, median: median)) }
                }
                samples[kind, default: []].append(cents)
                if samples[kind]!.count > 20 { samples[kind]!.removeFirst() }
                if inScope && !entry.merchant.isEmpty {
                    let key = Series(name: entry.merchant.lowercased(), cents: cents)
                    let month = calendar.dateInterval(of: .month, for: entry.date)!.start
                    byMonth[key, default: [:]][month, default: []].append(entry)
                }
            }
            guard selected else { continue }
            matched.append(entry)
            if calendar.isDateInWeekend(entry.date) { weekend.cents += cents } else { weekday.cents += cents }
            if entry.date < comparable.end { changes[kind, default: 0] += cents }
            totals[kind, default: 0] += cents
        }
        count = matched.count
        total = totals.values.reduce(0, +)
        let difference = changes.values.reduce(0, +)
        delta = prior == 0 ? nil : difference
        let kinds = Expense.Category.allCases
        let driverKind = kinds.max { a, b in
            difference < 0 ? changes[a, default: 0] > changes[b, default: 0]
                           : changes[a, default: 0] < changes[b, default: 0]
        }
        driver = prior > 0 && difference != 0 ? driverKind.map { ($0, changes[$0, default: 0]) } : nil
        leading = totals.isEmpty ? nil : kinds.max { totals[$0, default: 0] < totals[$1, default: 0] }
            .map { ($0, totals[$0, default: 0]) }
        weekdays = weekday
        weekends = weekend
        unusual = outliers.sorted { $0.entry.cents > $1.entry.cents }
        merchants = Dictionary(grouping: matched.filter { !$0.merchant.isEmpty }, by: { $0.merchant.lowercased() })
            .values.map { group in
                Merchant(id: group[0].merchant, cents: group.reduce(0) { $0 + $1.cents }, count: group.count)
            }.sorted { $0.cents == $1.cents ? $0.id < $1.id : $0.cents > $1.cents }
        recurring = byMonth.values.compactMap { months in
            for month in months.keys.sorted(by: >) {
                guard let entry = months[month]?.first, entry.date >= interval.start else { continue }
                let dates = (0...2).compactMap { offset -> Int? in
                    let key = calendar.date(byAdding: .month, value: -offset, to: month)!
                    guard let payments = months[key], payments.count == 1 else { return nil }
                    return calendar.component(.day, from: payments[0].date)
                }
                if dates.count == 3 && dates.max()! - dates.min()! <= 3 { return entry }
            }
            return nil
        }.sorted { $0.cents == $1.cents ? $0.merchant < $1.merchant : $0.cents > $1.cents }
    }

    private struct Series: Hashable {
        let name: String
        let cents: Int
    }
}

extension ExpenseInsights {
    public enum Focus: String, Sendable, CaseIterable {
        case change, category, merchant, unusual, recurring
    }

    /// The model chooses which verified observation to lead with. Never render generated prose.
    public var facts: [Focus] {
        var options: [Focus] = []
        if driver != nil { options.append(.change) }
        if !unusual.isEmpty { options.append(.unusual) }
        if !recurring.isEmpty { options.append(.recurring) }
        if leading != nil { options.append(.category) }
        if !merchants.isEmpty && count > 1 { options.append(.merchant) }
        return options
    }

    public var focusPrompt: String {
        var evidence = [String]()
        if let delta, let driver {
            evidence.append("change 总支出变化\(delta)分，变化最明显的同方向分类\(driver.category.rawValue)变化\(driver.cents)分")
        }
        if !unusual.isEmpty { evidence.append("unusual 异常大额\(unusual.count)笔") }
        if !recurring.isEmpty { evidence.append("recurring 疑似周期扣费\(recurring.count)项") }
        if let leading { evidence.append("category 最大分类\(leading.category.rawValue)共\(leading.cents)分") }
        if let top = merchants.first, count > 1 { evidence.append("merchant 最大商户共\(top.cents)分") }
        return """
        选择一个最值得关注的消费发现。优先关注异常和显著变化。只能返回一个候选英文标识，不要解释。
        合计\(total)分，\(count)笔
        \(evidence.joined(separator: "\n"))
        候选 \(facts.map(\.rawValue).joined(separator: " "))
        答案
        """
    }

    public func focus(_ response: String) -> Focus? {
        let id = response.trimmingCharacters(in: .whitespacesAndNewlines)
        return facts.first { $0.rawValue == id }
    }
}
