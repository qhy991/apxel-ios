import Foundation

/// Only accepts read-only ledger tools. The model cannot supply amounts, dates or account identifiers.
public struct ExpenseQuery: Sendable, Equatable {
    public enum Tool: String, Sendable, CaseIterable {
        case total, analysis, merchants, weekdays, recurring, unusual
    }

    public enum Filter: Sendable, Equatable {
        case coffee, category(Expense.Category), merchant(String)

        func includes(_ entry: Expense) -> Bool {
            switch self {
            case .category(let kind): return entry.category == kind
            case .merchant(let name): return entry.merchant.localizedCaseInsensitiveContains(name)
            case .coffee:
                return ["咖啡", "coffee", "星巴克", "瑞幸", "starbucks", "luckin", "café", "cafe"]
                    .contains(where: entry.merchant.localizedCaseInsensitiveContains)
            }
        }
    }

    public let tool: Tool
    public let modelSelected: Bool
    public let filter: Filter?
    public let interval: DateInterval
    public let supported: Bool
    let monthly: Bool

    static func recognizes(_ request: String) -> Bool {
        let text = request.lowercased()
        guard AssistantToolCall.eligible(text),
              !["提醒", "安排", "开会", "写一封", "约我", "日历", "日程", "邮件", "会议", "别忘", "订阅号", "取消订阅", "取消续费",
                "remind", "schedule", "calendar", "meeting", "mail", "unsubscribe"].contains(where: text.contains)
        else { return false }
        return ["消费", "支出", "开销", "花费", "花销", "花钱", "花了", "花得", "花的", "花多少", "喝了多少钱",
                "花最多", "钱去哪", "账本", "查账", "账单", "扣费", "扣款", "自动续费", "订阅费用", "订阅项目", "消费月报", "每月固定", "花在哪",
                "spend", "spent", "expenses", "recurring charge", "subscriptions"].contains(where: text.contains)
    }

    static func prompt(for request: String) -> String {
        if request.allSatisfy(\.isASCII) {
            return """
            你是个人账本工具路由器。按最后一条请求选择一个 tool，仅输出一个 JSON，禁止解释。只能使用示例中的 tool。
            How much have I spent on transport => {"tool":"total"}
            Analyze my spending => {"tool":"analysis"}
            Why did I spend so much => {"tool":"analysis"}
            List possible recurring charges => {"tool":"recurring"}
            What are my monthly subscriptions => {"tool":"recurring"}
            Compare weekend and weekday spending => {"tool":"weekdays"}
            Where did I spend the most over the last three months? => {"tool":"merchants"}
            Show my top merchants => {"tool":"merchants"}
            Show unusual expenses => {"tool":"unusual"}
            How much did I spend at Starbucks? => {"tool":"total"}
            \(request) =>
            """
        }
        return """
        你是个人账本工具路由器。按最后一条请求选择一个 tool，仅输出一个 JSON，禁止解释。只能使用示例中的 tool。
        这月餐饮总共花了多少钱 => {"tool":"total"}
        在瑞幸消费多少 => {"tool":"total"}
        最近消费为什么变多了 => {"tool":"analysis"}
        分析上个月的开销 => {"tool":"analysis"}
        哪些商家花钱最多 => {"tool":"merchants"}
        最近三个月我在哪家店消费最高 => {"tool":"merchants"}
        比较周末和工作日的消费差异 => {"tool":"weekdays"}
        哪些是每月固定扣费 => {"tool":"recurring"}
        帮我列出可能的自动续费 => {"tool":"recurring"}
        查一下异常大额支出 => {"tool":"unusual"}
        \(request) =>
        """
    }

    static func decode(_ output: String) -> Tool? {
        guard output.utf8.count < 128 else { return nil }
        let body = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.contains(/^\{\s*"tool"\s*:\s*"[a-z]+"\s*\}$/) else { return nil }
        let value = body.filter { !$0.isWhitespace }
        return Tool.allCases.first { value == #"{"tool":"\#($0.rawValue)"}"# }
    }

    init(_ request: String, selected: Tool?, now: Date, calendar: Calendar) {
        let text = request.lowercased()
        func has(_ terms: String...) -> Bool { terms.contains(where: text.contains) }
        let fallback: Tool
        if has("续费", "订阅", "扣款", "扣费", "subscription", "recurring") { fallback = .recurring }
        else if has("异常", "大额", "unusual", "outlier") { fallback = .unusual }
        else if has("周末", "工作日", "weekend", "weekday") { fallback = .weekdays }
        else if has("哪家", "商家", "排行", "商户", "where", "merchant", "store") { fallback = .merchants }
        else if has("分析", "开销", "花在哪", "为什么", "变化", "钱去哪", "月报", "why", "analy", "change") { fallback = .analysis }
        else { fallback = .total }
        // A smaller model may produce valid JSON for an incompatible operation.
        // Bind explicit comparisons and lists to the requested metric, leaving open questions to the model.
        let explicit = has("自动续费", "订阅", "recurring", "subscription", "异常", "unusual", "大额",
                           "哪家", "排行", "where did", "分析", "analy", "为什么", "周末", "weekend",
                           "多少钱", "how much")
        let accepted = selected != nil && (!explicit || selected == fallback)
        tool = accepted ? selected! : fallback
        modelSelected = accepted

        if let name = ["瑞幸", "星巴克", "luckin", "starbucks", "美团", "滴滴", "京东", "淘宝", "麦当劳", "肯德基", "奶茶", "外卖", "地铁", "公交", "打车"]
            .first(where: text.contains) {
            filter = .merchant(name)
        } else if has("咖啡", "coffee") {
            filter = .coffee
        } else if has("餐饮", "吃饭", "food", "dining") { filter = .category(.dining) }
        else if has("交通", "出行", "transport", "travel") { filter = .category(.travel) }
        else if has("医疗", "看病", "healthcare") { filter = .category(.health) }
        else if has("购物", "shopping") { filter = .category(.shopping) }
        else if has("生活缴费", "bills") { filter = .category(.bills) }
        else if tool != .merchants, let match = text.firstMatch(of: /(?:在|给| at )([^，。？！?]{2,32}?)(?:一共|总共|花|消费|支出|付款|[?？]|$)/),
                !match.1.contains("哪") {
            filter = .merchant(String(match.1).trimmingCharacters(in: .whitespaces))
        } else { filter = nil }

        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let month = calendar.dateInterval(of: .month, for: now)!
        var start = month.start
        var end = tomorrow
        var valid = true
        var isMonth = true
        if has("上个月", "上月", "last month", "previous month") {
            start = ExpenseReport.previousMonth(for: now, calendar: calendar)
            end = month.start
        } else if has("昨天", "昨日", "yesterday", "今天", "今日", "today") {
            if has("昨天", "昨日", "yesterday") { end = today }
            start = calendar.date(byAdding: .day, value: -1, to: end)!
            isMonth = false
        } else if let match = text.firstMatch(of: /(?:最近|近|过去|last |past )\s*(\d+|一|两|二|三|六|七|十二|three|six|seven)\s*(个月|月|天|months?|days?)/) {
            let numbers = ["一":1,"两":2,"二":2,"三":3,"六":6,"七":7,"十二":12,"three":3,"six":6,"seven":7]
            let count = Int(match.1) ?? numbers[String(match.1)] ?? 0
            let days = match.2 == "天" || match.2.hasPrefix("day")
            valid = (1...(days ? 366 : 12)).contains(count)
            if valid {
                start = days ? calendar.date(byAdding: .day, value: -count, to: end)!
                    : calendar.date(byAdding: .month, value: 1 - count, to: month.start)!
            }
            isMonth = !days && count == 1
        } else if has("今年", "this year") {
            start = calendar.dateInterval(of: .year, for: now)!.start
            isMonth = false
        } else if text.contains(/(?:\d|[一二三四五六七八九十])+(?:个?月|年|天|日|周)|去年|本周|这周|上周|下月|明天|last year|week\b/) {
            valid = false
        } else if tool == .recurring && !has("本月", "这个月", "这月", "this month") {
            // Include the last completed month even before this month's billing date.
            start = ExpenseReport.previousMonth(for: now, calendar: calendar)
            isMonth = false
        }
        interval = DateInterval(start: start, end: end)
        supported = valid
        monthly = isMonth
    }
}
