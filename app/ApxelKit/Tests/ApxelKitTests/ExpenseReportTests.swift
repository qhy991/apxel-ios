import Foundation
import Testing
@testable import ApxelKit

@Suite("Monthly spending")
struct ExpenseReportTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func add(_ amount: String, at day: Date, to book: inout ExpenseBook,
             merchant: String = "咖啡店", pending: Bool = false) {
        book.ingest([ReceiptLine("支付成功"), ReceiptLine(merchant),
                     ReceiptLine("¥" + amount, confidence: pending ? 0.1 : 1)],
                    asset: UUID().uuidString, date: day)
    }

    @Test func yearBoundaryAndCompletedMonth() {
        let delivery = date(2027, 1, 1, 9)
        let start = ExpenseReport.previousMonth(for: delivery, calendar: calendar)
        #expect(start == date(2026, 12, 1))
        var book = ExpenseBook()
        add("12.01", at: date(2026, 11, 30, 23), to: &book)
        add("10.00", at: start, to: &book)
        add("15.01", at: date(2026, 12, 31, 23), to: &book, merchant: "地铁")
        add("99.99", at: date(2027, 1, 1), to: &book)
        let report = ExpenseReport(book: book, date: start, now: delivery, calendar: calendar)
        #expect(report.total == 2501)
        #expect(report.previousTotal == 1201)
        #expect(report.average == 1251)
        #expect(report.categories.first?.id == .travel)
        #expect(report.peak?.id == 31)
        #expect(report.days.count == 31)
        #expect(report.days[1].cents == 0)
        #expect(report.comparedDays == nil)
        #expect(report.largest?.cents == 1501)
    }

    @Test func compareElapsedDaysAndExcludeReview() throws {
        let now = date(2026, 12, 16, 18)
        var book = ExpenseBook()
        add("20.00", at: date(2026, 11, 16), to: &book)
        add("80.00", at: date(2026, 11, 17), to: &book)
        add("15.00", at: date(2026, 12, 11), to: &book)
        add("35.00", at: date(2026, 12, 13), to: &book, pending: true)
        func report() -> ExpenseReport { ExpenseReport(book: book, date: now, now: now, calendar: calendar) }
        #expect(report().change == -0.25)
        #expect(report().comparedDays == 16)
        #expect(report().posted.count == 1)
        var reviewed = try #require(report().pending.first)
        reviewed.pending = false
        book.update(reviewed)
        #expect(report().change == 1.5)
        #expect(report().categories.first?.count == 2)
        book.remove(reviewed.id)
        #expect(report().total == 1500)
    }

    @Test func leapMonthAndShorterPreviousPeriod() {
        let now = date(2024, 3, 30, 19)
        var book = ExpenseBook()
        add("10.00", at: date(2024, 2, 29), to: &book)
        add("20.00", at: date(2024, 3, 29), to: &book)
        add("50.00", at: date(2024, 3, 30), to: &book)
        let report = ExpenseReport(book: book, date: now, now: now, calendar: calendar)
        #expect(report.total == 7000)
        #expect(report.comparedDays == 29)
        #expect(report.change == 1)
        let feb = ExpenseReport(book: book, date: date(2024, 2, 10), now: now, calendar: calendar)
        #expect(feb.days.count == 29)
        #expect(feb.change == nil)
    }

    @Test func emptyMonth() {
        let report = ExpenseReport(book: ExpenseBook(), date: date(2026, 12, 12), now: date(2027, 1, 1), calendar: calendar)
        #expect(report.total == 0)
        #expect(report.average == 0)
        #expect(report.change == nil)
        #expect(report.peak == nil)
        #expect(report.categories.isEmpty)
    }
}

extension ExpenseReportTests {
    private func query(_ text: String) -> ExpenseQuery {
        ExpenseQuery(text, selected: nil, now: date(2026, 12, 16, 13), calendar: calendar)
    }

    @Test func naturalQuestions() {
        let examples: [(String, ExpenseQuery.Tool)] = [
            ("我这个月喝了多少钱的咖啡？", .total),
            ("过去三个月，我在哪家店花的钱最多？", .merchants),
            ("帮我分析一下最近为什么开销这么大。", .analysis),
            ("列出我所有可能的自动续费项目。", .recurring),
            ("这个月周末和工作日的消费有什么区别？", .weekdays),
            ("最近有哪些异常消费？", .unusual),
            ("Where did I spend the most over the last three months?", .merchants),
            ("分析本月开销", .analysis)
        ]
        for (question, expected) in examples {
            #expect(ExpenseQuery.recognizes(question))
            #expect(query(question).tool == expected)
            #expect(query(question).supported)
            #expect(query(question).filter == (expected == .total ? .coffee : nil))
        }
        #expect(!ExpenseQuery.recognizes("明天提醒我检查自动续费"))
        #expect(!ExpenseQuery.recognizes("帮我写封邮件说明开销"))
        #expect(!ExpenseQuery.recognizes("日程\n本月消费"))
        #expect(!query("过去500天消费").supported)
        #expect(!query("上周消费").supported)
        #expect(query("昨天消费").interval.start == date(2026,12,15))
        #expect(query("最近7天开销").interval.start == date(2026,12,10))
    }

    @Test func merchantFiltersAndMultipleMonths() {
        var book = ExpenseBook()
        add("55.00", at: date(2026,9,30), to: &book)
        add("12.00", at: date(2026,10,1), to: &book, merchant: "示例餐厅")
        add("12.00", at: date(2026,11,1), to: &book, merchant: "示例餐厅")
        add("15.50", at: date(2026,12,1), to: &book, merchant: "瑞幸")
        add("5.15", at: date(2026,12,2), to: &book, merchant: "星巴克")
        add("10.00", at: date(2026,12,3), to: &book, merchant: "地铁")
        add("80.00", at: date(2026,12,5), to: &book, pending: true)
        add("99.00", at: date(2026,12,17), to: &book)
        func answer(_ text: String) -> ExpenseInsights { ExpenseInsights(book: book, query: query(text), calendar: calendar) }
        let three = answer("过去三个月，我在哪家店花的钱最多？")
        #expect(three.interval.start == date(2026,10,1))
        #expect(three.merchants.first?.id == "示例餐厅")
        #expect(three.merchants.first?.count == 2)
        #expect(three.total == 5465)
        #expect(answer("本月喝咖啡花了多少钱？").total == 2065)
        #expect(answer("上月在示例餐厅消费多少").total == 1200)
        #expect(answer("本月在星巴克花了多少钱").total == 515)
        #expect(answer("本月在未知餐馆消费了多少").total == 0)
        #expect(answer("本月交通支出").total == 1000)
        let week = answer("周末和工作日消费")
        #expect(week.weekdays.days == 12)
        #expect(week.weekends.days == 4)
        #expect(week.weekdays.average == 255)
        #expect(week.weekends.average == 0)
        #expect(answer("今天消费").weekends.average == nil)
    }

    @Test func explicitRequestsRejectIncompatibleModelGuesses() {
        for (question, guessed, requested) in [
            ("List possible recurring charges", ExpenseQuery.Tool.total, ExpenseQuery.Tool.recurring),
            ("比较周末和工作日的消费", .unusual, .weekdays),
            ("Analyze my spending this month", .total, .analysis),
            ("列出可能的自动续费", .total, .recurring)
        ] {
            let plan = ExpenseQuery(question, selected: guessed, now: date(2026,12,16), calendar: calendar)
            #expect(plan.tool == requested && !plan.modelSelected)
        }
        #expect(ExpenseQuery.decode(#"{"tool":"t o t a l"}"#) == nil)
        #expect(ExpenseQuery.decode(#"{ "tool" : "total" }"#) == .total)
    }

    @Test func monthlyPatternsExcludeUnconfirmedAndRepeatedPurchases() {
        var book = ExpenseBook()
        for (month, day) in [(12,31), (1,31), (2,28)] {
            let year = month == 12 ? 2025 : 2026
            add("25.00", at: date(year,month,day), to: &book, merchant: "示例音乐")
            add("19.99", at: date(year,month,2), to: &book, merchant: "示例视频", pending: month == 1)
            add("22.00", at: date(year,month,3), to: &book)
            add("22.00", at: date(year,month,8), to: &book)
        }
        let now = date(2026,3,1)
        let billing = ExpenseQuery("可能的自动续费", selected: nil, now: now, calendar: calendar)
        let findings = ExpenseInsights(book: book, query: billing, calendar: calendar)
        #expect(findings.recurring.map(\.merchant) == ["示例音乐"])
        #expect(findings.focus("recurring") == .recurring)
        #expect(findings.focus("unusual") == nil)
        #expect(!findings.focusPrompt.contains("示例音乐"))
        #expect(!findings.focusPrompt.contains("咖啡店"))
    }

    @Test func comparableGrowthAndOutliers() {
        var book = ExpenseBook()
        let now = date(2024,3,30)
        for day in 1...5 { add("10.00", at: date(2024,2,day), to: &book) }
        add("80.00", at: date(2024,3,1), to: &book)
        add("75.00", at: date(2024,3,2), to: &book, pending: true)
        add("900.00", at: now, to: &book, merchant: "地铁")
        let report = ExpenseReport(book: book, date: now, now: now, calendar: calendar)
        let data = ExpenseInsights(book: book, report: report, calendar: calendar)
        #expect(data.total == report.total)
        #expect(data.delta == 3000)
        #expect(data.driver?.category == .dining)
        #expect(data.leading?.category == .travel)
        #expect(data.unusual.map(\.median) == [1000])
        #expect(data.unusual.first?.entry.cents == 8000)
    }
}
