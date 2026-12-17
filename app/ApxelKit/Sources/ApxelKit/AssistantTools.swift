import Foundation

/// The model can propose a read or a draft. Saving, sending and deleting are not part of this vocabulary.
public struct AssistantToolCall: Sendable, Equatable {
    public enum Tool: String, Sendable, Decodable, CaseIterable {
        case agenda, free, prep, block, event, reminder = "remind", mail, chat, weather

        var requiresTitle: Bool { self == .block || self == .event || self == .reminder }
    }

    public let tool: Tool
    public let title: String?

    public static func prompt(for request: String) -> String {
        let example = WeatherQuery.direct(request) ? "北京明天会下雨吗 => {\"tool\":\"weather\"}\n" : ""
        return """
        你是日程工具路由器。按最后一条请求选择一个 tool，仅输出一个 JSON，禁止解释。只能使用示例中的 tool。title 必须逐字复制请求里实际的任务，不能编造。
        今天要做些什么 => {"tool":"agenda"}
        明天还有啥安排 => {"tool":"agenda"}
        周三忙不忙 => {"tool":"free"}
        这周五有空吗 => {"tool":"free"}
        每场会议前留二十分钟准备 => {"tool":"prep"}
        会前留点准备时间 => {"tool":"prep"}
        找时间写报告 => {"tool":"block","title":"写报告"}
        明天抽空跟小李聊预算 => {"tool":"block","title":"跟小李聊预算"}
        下午三点约小吴开会 => {"tool":"event","title":"约小吴开会"}
        明天九点别忘了去买菜 => {"tool":"remind","title":"去买菜"}
        下午两点提醒我交材料 => {"tool":"remind","title":"交材料"}
        写封邮件 => {"tool":"mail"}
        你好 => {"tool":"chat"}
        请介绍一下北京 => {"tool":"chat"}
        \(example)\(request) =>
        """
    }

    /// Deliberately accept only a complete object, with no duplicate or additional arguments.
    /// Validate the grammar before decoding escapes. Never look for snippets within a reply.
    public static func decode(_ response: String, request: String) -> AssistantToolCall? {
        guard response.utf8.count <= 1024 else { return nil }
        var body = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```json\n"), body.hasSuffix("\n```") {
            body = String(body.dropFirst(8).dropLast(4))
        }
        let toolField = #""tool"\s*:\s*"[a-z]+""#
        let titleField = #""title"\s*:\s*"(?:[^"\\]|\\.)*""#
        let shape = #"^\s*\{\s*(?:\#(toolField)(?:\s*,\s*\#(titleField))?|\#(titleField)\s*,\s*\#(toolField))\s*\}\s*$"#
        struct Proposal: Decodable { let tool: Tool; let title: String? }
        guard body.range(of: shape, options: .regularExpression) != nil,
              let result = try? JSONDecoder().decode(Proposal.self, from: Data(body.utf8)) else { return nil }
        if result.tool == .weather {
            guard result.title == nil, WeatherQuery.direct(request) else { return nil }
            return AssistantToolCall(tool: .weather, title: nil)
        }
        if result.tool.requiresTitle {
            guard let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (1...120).contains(title.count), title.rangeOfCharacter(from: .controlCharacters) == nil,
                  request.contains(title) else { return nil }
            return AssistantToolCall(tool: result.tool, title: title)
        }
        // Qwen3 sometimes echoes the entire mail request as a title.
        // Discard only that exact echo. Draft details still come from the user.
        guard result.title == nil || (result.tool == .mail && result.title == request) else { return nil }
        return AssistantToolCall(tool: result.tool, title: nil)
    }

    public static func eligible(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 1024 && !text.contains("\n") &&
            !text.contains("<|") && !text.contains("=>") && !text.contains("{")
    }

}

/// Tool results contain only candidate start times. No event text enters the second turn.
public struct BookingOptions: Sendable, Equatable {
    public enum Choice: String, Sendable { case early, late, list, only, manual }

    public let starts: [Date]
    public let minutes: Int
    public let choice: Choice
    let title: String
    let alert: Int?
    let invitation: Bool

    static func candidates(_ gaps: [DateInterval], minutes: Int) -> [Date] {
        let duration = TimeInterval(minutes * 60)
        return gaps.flatMap { gap -> [Date] in
            let last = gap.end.addingTimeInterval(-duration)
            return last > gap.start ? [gap.start, last] : [gap.start]
        }
    }

    static func prompt(request: String, early: Date, late: Date, calendar: Calendar) -> String {
        func clock(_ date: Date) -> String {
            String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        }
        return """
        你是日程工具路由器。按最后一条请求选择一个 tool，仅输出一个 JSON，禁止解释。只能使用示例中的 tool。查到可用时间 [\(clock(early)),\(clock(late))]。默认选early。
        明天下午找时间商量合同，提前十分钟提醒我 => {"tool":"early"}
        中午抽空聊工作，尽量晚一点 => {"tool":"late"}
        今天抽空开会，越晚越好 => {"tool":"late"}
        给我几个时间自己选 => {"tool":"list"}
        明天找时间见小李，越早越好 => {"tool":"early"}
        找个时间买东西，靠后一点 => {"tool":"late"}
        明天下午想抽半小时和小李聊工作 => {"tool":"early"}
        \(request) =>
        """
    }

    static func decode(_ response: String) -> Choice {
        guard response.utf8.count < 128 else { return .manual }
        let pattern = #"^\s*\{\s*"tool"\s*:\s*"(early|late|list)"\s*\}\s*$"#
        guard response.range(of: pattern, options: .regularExpression) != nil,
              let object = try? JSONDecoder().decode([String: String].self, from: Data(response.utf8)),
              let tool = object["tool"], let choice = Choice(rawValue: tool) else { return .manual }
        return choice
    }

    func draft(at start: Date) -> ScheduleDraft {
        var draft = ScheduleDraft(kind: .event, title: title, start: start, minutes: minutes, alert: alert)
        draft.requiresFreeTime = true
        draft.invitation = invitation
        return draft
    }
}

/// A suggested preparation block ends exactly at the meeting start. Only the
/// user can turn a suggestion into an event, and the store rechecks it at save time.
public struct MeetingPreparation: Identifiable, Sendable, Equatable {
    public let meeting: AgendaItem
    public let window: DateInterval
    public let conflicts: [AgendaItem]
    public let tooLate: Bool
    public var id: String { meeting.id }
    public var reserved: Bool {
        conflicts.contains { $0.preparation && $0.interval == window && $0.title.hasSuffix(" · " + meeting.title) }
    }
    public var available: Bool { !tooLate && conflicts.isEmpty }

    public static func suggestions(day: DateInterval, minutes: Int, events: [AgendaItem],
                                   now: Date) -> [MeetingPreparation] {
        guard (1...180).contains(minutes) else { return [] }
        let busy = events.filter { $0.busy && $0.interval.duration > 0 }
            .sorted { $0.interval.start < $1.interval.start }
        return busy.compactMap { event in
            let start = event.interval.start
            guard !event.allDay, !event.preparation, start >= day.start, start < day.end, start > now else { return nil }
            let window = DateInterval(start: start.addingTimeInterval(-Double(minutes) * 60), end: start)
            return MeetingPreparation(meeting: event, window: window,
                                      conflicts: busy.filter { $0.conflicts(with: window) },
                                      tooLate: window.start < now)
        }
    }
}
