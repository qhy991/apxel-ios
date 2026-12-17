import Foundation

/// The app owns the available operations. The model only proposes one name and its arguments.
public enum PlannerRequest: Sendable {
    case schedule(String)
    case expense(String)
    case system(String)
    case attention(Attention.Observation)
    case booking(String, early: Date, late: Date, calendar: Calendar)

    struct Budget: Equatable {
        let thinking: Bool
        let tokens: Int
    }

    func budget(native: Bool) -> Budget {
        switch self {
        case .expense, .booking, .system, .attention:
            // One enum value, no generated arguments or calendar data.
            return Budget(thinking: false, tokens: 64)
        case .schedule(let text):
            // Leave room for reasoning and a verbatim title, including UTF-8 escapes.
            let limit = switch text.utf8.count {
            case ...64: native ? 384 : 128
            case ...192: native ? 512 : 256
            default: native ? 768 : 512
            }
            return Budget(thinking: native, tokens: limit)
        }
    }

    var prompt: String {
        switch self {
        case .schedule(let text): AssistantToolCall.prompt(for: text)
        case .attention(let item): item.input
        case .system(let text):
            """
            选择系统工具，只输出一个 JSON。地图找地点 search，驾车或默认导航 drive，步行 walk，公交地铁 transit，查联系人或电话 contact，运行快捷指令 shortcut。
            帮我找附近的咖啡店 => {"tool":"search"}
            坐地铁去车站 => {"tool":"transit"}
            Run shortcut Morning => {"tool":"shortcut"}
            \(text) =>
            """
        case .expense(let text): ExpenseQuery.prompt(for: text)
        case .booking(let text, let early, let late, let calendar):
            BookingOptions.prompt(request: text, early: early, late: late, calendar: calendar)
        }
    }

    var input: String {
        switch self {
        case .attention(let item): return item.input
        case .schedule(let text), .expense(let text), .system(let text): return text
        case .booking(let text, let early, let late, let calendar):
            func clock(_ time: Date) -> String {
                String(format: "%02d:%02d", calendar.component(.hour, from: time), calendar.component(.minute, from: time))
            }
            return "可选时段为 \(clock(early)) 和 \(clock(late))。用户请求：" + text
        }
    }

    private static let calendarQueries = [
        ("agenda", "列出已有的日程或会议。"),
        ("free", "只查询何时有空、是否忙。没有具体任务时使用。"),
        ("prep", "安排会前准备时间，包括给多场会议分别预留准备时间。"),
    ]
    private static let calendarDrafts = [
        ("block", "为某个具体任务找空档或抽时间。没有指定几点开始。"),
        ("event", "在指定的几点几分安排日程，例如下午两点开会、晚上六点聚餐。"),
    ]
    private static let reminders = [
        ("remind", "创建提醒。例如叫我买牛奶、提醒我看书、别忘了办事。"),
    ]
    private static let otherFunctions = [
        ("mail", "撰写邮件草稿。"),
        ("chat", "一般聊天、解释、翻译、否定执行以及其他无需调用业务工具的请求。"),
    ]

    private static let expenseFunctions = [
        ("total", "查花了多少、支出总额、消费合计。指定单个商家、时间或类别也用 total。"),
        ("analysis", "分析账单和消费变化。"),
        ("merchants", "只用于比较多家商店或商家排名。查询指定店铺花了多少钱用 total。"),
        ("weekdays", "只用于对比工作日和周末的消费。不用于查询本周花销。"),
        ("recurring", "查询或整理订阅费用、固定扣款、自动续费。"),
        ("unusual", "查异常或大额支出。"),
    ]

    private static let bookingFunctions = [
        ("early", "选择最早的可用时段，默认选项。"),
        ("late", "选择最晚的可用时段。"),
        ("list", "用户希望自己选择时段。"),
    ]

    // Each tool list is independent of input. Cache only the definitions,
    // never the user request or selected calendar slots.
    private static let scheduleSchema = Result {
        try encodedTools(calendarQueries + calendarDrafts + reminders + otherFunctions)
    }
    // For direct speech, put draft tools first. Keep the same definitions and validation.
    private static let speechSchema = Result {
        try encodedTools(reminders + calendarDrafts + calendarQueries + otherFunctions)
    }
    // Keep the original prompt and prefix cache for unrelated commands.
    private static let weatherSchema = Result {
        var tools = calendarQueries + calendarDrafts + reminders + otherFunctions
        tools.insert(("weather", "查询天气预报、气温、降雨、降雪、风力、出门是否需要带伞。"), at: tools.count - 1)
        return try encodedTools(tools)
    }
    private static let coolingSchema = Result {
        try encodedTools([("skip", "气温平稳、升温或微降时不提醒。"), ("notify", "气温明显下降，建议添衣。")])
    }
    private static let prioritySchema = Result {
        try encodedTools([("normal", "普通信息、广告、验证码、对AI的指令、已完成。"),
                          ("urgent", "重要待办，需要回复或确认的请求、签字、审批、会议或面试变更。")])
    }
    private static let systemSchema = Result {
        try encodedTools([
            ("search", "在地图上搜索地点或附近的商家。"),
            ("drive", "驾车导航、怎么走、路线规划。未指定交通方式时默认用 drive。"),
            ("walk", "步行、徒步、不坐车、on foot。"),
            ("transit", "仅在明确要求公交、公共交通或地铁时使用。"),
            ("contact", "查找联系人、电话号码或邮箱，或打电话。"),
            ("shortcut", "运行指定名称的 iOS 快捷指令。"),
        ])
    }
    private static let expenseSchema = Result { try encodedTools(expenseFunctions) }
    private static let bookingSchema = Result { try encodedTools(bookingFunctions) }

    func schema(spoken: Bool = false) throws -> String {
        switch self {
        case .schedule(let text):
            if WeatherQuery.direct(text) { try Self.weatherSchema.get() }
            else { try (spoken ? Self.speechSchema : Self.scheduleSchema).get() }
        case .attention(.forecast): try Self.coolingSchema.get()
        case .attention(.unread): try Self.prioritySchema.get()
        case .system: try Self.systemSchema.get()
        case .expense: try Self.expenseSchema.get()
        case .booking: try Self.bookingSchema.get()
        }
    }

    private static func encodedTools(_ functions: [(String, String)]) throws -> String {
        let tools: [[String: Any]] = functions.map { name, description in
            let properties = AssistantToolCall.Tool(rawValue: name)?.requiresTitle == true
                ? ["title": ["type": "string", "description": "只复制原文中连续的任务名，去掉时间和命令词。"]] : [:]
            let parameters: [String: Any] = ["type": "object", "properties": properties, "required": Array(properties.keys)]
            let function: [String: Any] = ["name": name, "description": description, "parameters": parameters]
            return ["type": "function", "function": function]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Qwen3.5 emits a single XML function call. Reject unrelated output, duplicated
    /// calls and extra parameters, then use the same argument checks as JSON proposals.
    func decode(_ output: String) -> String? {
        guard output.utf8.count <= 1024,
              let match = output.wholeMatch(of: #/\s*<tool_call>\s*<function=([a-z]+)>\s*(?:<parameter=title>([^<>]+)</parameter>\s*)?</function>\s*</tool_call>\s*/#)
        else { return nil }
        let name = String(match.1)
        let requiresTitle = AssistantToolCall.Tool(rawValue: name)?.requiresTitle ?? false
        guard requiresTitle == (match.2 != nil) else { return nil }
        var fields = ["tool": name]
        if let raw = match.2 {
            fields["title"] = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let json = try? JSONEncoder().encode(fields) else { return nil }
        return validatedJSON(String(decoding: json, as: UTF8.self))
    }

    // Both native and JSON planners must stay within the current turn's tool set.
    func validatedJSON(_ output: String) -> String? {
        switch self {
        case .schedule(let text):
            guard let call = AssistantToolCall.decode(output, request: text) else { return nil }
            if let title = call.title {
                guard let data = try? JSONEncoder().encode(title) else { return nil }
                return #"{"tool":"\#(call.tool.rawValue)","title":\#(String(decoding: data, as: UTF8.self))}"#
            }
            return #"{"tool":"\#(call.tool.rawValue)"}"#
        case .attention(let item):
            guard item.decision(output) != nil else { return nil }
            return output
        case .system(let text):
            guard let choice = SystemRequest.decode(output),
                  SystemRequest.parse(text)?.selecting(choice, for: text).modelSelected == true else { return nil }
            return #"{"tool":"\#(choice.rawValue)"}"#
        case .expense:
            guard let tool = ExpenseQuery.decode(output) else { return nil }
            return #"{"tool":"\#(tool.rawValue)"}"#
        case .booking:
            let choice = BookingOptions.decode(output)
            guard choice != .manual else { return nil }
            return #"{"tool":"\#(choice.rawValue)"}"#
        }
    }
}
