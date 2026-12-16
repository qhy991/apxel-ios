import Foundation

/// A live calendar-month projection of the local ledger. Money stays in integer cents.
public struct ExpenseReport: Sendable {
    public struct Day: Identifiable, Sendable {
        public let id: Int
        public let cents: Int
    }

    public struct Group: Identifiable, Sendable {
        public let id: Expense.Category
        public let cents: Int
        public let count: Int
    }

    public let month: DateInterval
    let elapsed: DateInterval
    let comparable: DateInterval
    let previous: DateInterval
    public let current: Bool
    public let posted: [Expense]
    public let pending: [Expense]
    public let total: Int
    public let previousTotal: Int
    public let days: [Day]
    public let categories: [Group]
    public let largest: Expense?
    public let peak: Day?
    public let comparedDays: Int?

    public var average: Int {
        guard !posted.isEmpty else { return 0 }
        return (total + posted.count / 2) / posted.count
    }

    public static func previousMonth(for date: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.dateInterval(of: .month, for: date)!.start
        return calendar.date(byAdding: .month, value: -1, to: start)!
    }

    public init(book: ExpenseBook, date: Date, now: Date = Date(), calendar: Calendar = .current) {
        let interval = calendar.dateInterval(of: .month, for: min(date, now))!
        let prior = Self.previousMonth(for: interval.start, calendar: calendar)
        let isCurrent = now < interval.end
        let length = calendar.range(of: .day, in: .month, for: interval.start)!.count
        let day = calendar.component(.day, from: now)
        let priorLength = calendar.range(of: .day, in: .month, for: prior)!.count
        let partial = isCurrent && day < length
        let cutoff = partial ? min(day, priorLength) : priorLength
        let priorEnd = calendar.date(byAdding: .day, value: cutoff, to: prior)!
        let currentEnd = partial ? calendar.date(byAdding: .day, value: day, to: interval.start)! : interval.end
        let comparableEnd = partial ? calendar.date(byAdding: .day, value: cutoff, to: interval.start)! : interval.end

        var history = 0
        var included = 0
        var amounts = Array(repeating: 0, count: length)
        var groups = [Expense.Category: (cents: Int, count: Int)]()
        var confirmed: [Expense] = []
        var review: [Expense] = []
        for entry in book.entries where entry.date >= prior && entry.date < currentEnd {
            if entry.date < interval.start {
                if !entry.pending && entry.date < priorEnd { history += entry.cents }
            } else if entry.pending {
                review.append(entry)
            } else {
                confirmed.append(entry)
                if entry.date < comparableEnd { included += entry.cents }
                amounts[calendar.component(.day, from: entry.date) - 1] += entry.cents
                groups[entry.category, default: (0, 0)].cents += entry.cents
                groups[entry.category, default: (0, 0)].count += 1
            }
        }
        month = interval
        elapsed = DateInterval(start: interval.start, end: currentEnd)
        comparable = DateInterval(start: interval.start, end: comparableEnd)
        previous = DateInterval(start: prior, end: priorEnd)
        current = isCurrent
        comparedDays = partial ? cutoff : nil
        comparisonTotal = included
        previousTotal = history
        posted = confirmed.sorted { $0.date > $1.date }
        pending = review.sorted { $0.date > $1.date }
        total = amounts.reduce(0, +)
        days = amounts.enumerated().map { Day(id: $0.offset + 1, cents: $0.element) }
        peak = total == 0 ? nil : days.max { $0.cents < $1.cents }
        largest = posted.max { $0.cents < $1.cents }
        categories = Expense.Category.allCases.compactMap { kind in
            guard let item = groups[kind] else { return nil }
            return Group(id: kind, cents: item.cents, count: item.count)
        }.sorted { $0.cents > $1.cents }
    }

    public let comparisonTotal: Int
    public var change: Double? {
        guard previousTotal > 0 else { return nil }
        return Double(comparisonTotal - previousTotal) / Double(previousTotal)
    }
}
