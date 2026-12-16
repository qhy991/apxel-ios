import Foundation

/// The app owns the available operations. The model only proposes one name and its arguments.
public enum PlannerRequest: Sendable {
    case schedule(String)
    case expense(String)
    case booking(String, early: Date, late: Date, calendar: Calendar)

    var prompt: String {
        switch self {
        case .schedule(let text): AssistantToolCall.prompt(for: text)
        case .expense(let text): ExpenseQuery.prompt(for: text)
        case .booking(let text, let early, let late, let calendar):
            BookingOptions.prompt(request: text, early: early, late: late, calendar: calendar)
        }
    }

    var input: String {
        switch self {
        case .schedule(let text), .expense(let text): return text
        case .booking(let text, let early, let late, let calendar):
            func clock(_ time: Date) -> String {
                String(format: "%02d:%02d", calendar.component(.hour, from: time), calendar.component(.minute, from: time))
            }
            return "可选时段为 \(clock(early)) 和 \(clock(late))。用户请求：" + text
        }
    }

    private var functions: [(String, String)] {
        switch self {
        case .schedule:
            [("agenda", "查看已有日程或会议列表，不查空闲。"),
             ("free", "查询空闲时间或是否有空，不安排任务。"),
             ("prep", "为会议预留准备时间。"),
             ("block", "寻找空闲时段做一件指定的事。"),
             ("event", "创建日程或安排具体时间的活动。"),
             ("remind", "为用户创建提醒事项。"),
             ("mail", "撰写邮件草稿。"),
             ("chat", "一般聊天、解释、翻译、否定执行以及其他无需调用业务工具的请求。")]
        case .expense:
            [("total", "查消费总额。"), ("analysis", "分析账单和消费变化。"),
             ("merchants", "按商户排名。"), ("weekdays", "比较工作日与周末。"),
             ("recurring", "查固定扣款、订阅及自动续费。"), ("unusual", "查异常或大额支出。")]
        case .booking:
            [("early", "选择最早的可用时段，默认选项。"), ("late", "选择最晚的可用时段。"),
             ("list", "用户希望自己选择时段。")]
        }
    }

    private func needsTitle(_ function: String) -> Bool {
        ["event", "remind", "block"].contains(function)
    }

    func schema() throws -> String {
        let tools: [[String: Any]] = functions.map { name, description in
            let properties = needsTitle(name)
                ? ["title": ["type": "string", "description": "从用户请求中逐字复制的任务标题，不要改写。"]] : [:]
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
        guard functions.contains(where: { $0.0 == name }), needsTitle(name) == (match.2 != nil) else { return nil }
        // Preserve the key order required by the strict JSON call decoder.
        if let raw = match.2 {
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= 120, input.contains(title),
                  title.rangeOfCharacter(from: .controlCharacters) == nil,
                  let data = try? JSONEncoder().encode(title) else { return nil }
            return #"{"tool":"\#(name)","title":\#(String(decoding: data, as: UTF8.self))}"#
        }
        return #"{"tool":"\#(name)"}"#
    }
}
