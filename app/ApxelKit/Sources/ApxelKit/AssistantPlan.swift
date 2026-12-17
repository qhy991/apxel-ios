import Foundation

/// Only these actions can come from text. Committing a draft is a separate UI operation.
public enum AssistantAction: Equatable, Sendable {
    case agenda(DateInterval)
    case availability(DateInterval, minutes: Int)
    case preparation(DateInterval, minutes: Int)
    case reserve(DateInterval, minutes: Int, title: String, alert: Int?, invitation: Bool)
    case review(ScheduleDraft)
    case mail(String)
    case inbox
    case clarify
    case conversation
}

public struct ScheduleDraft: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case event, reminder }

    public let id = UUID()
    public var kind: Kind
    public var title: String
    public var start: Date
    public var minutes: Int
    public var alert: Int?
    public var location = ""
    public var invitation = false
    public var requiresFreeTime = false
    public var needsTime = false
    public var preparationFor: String?

    public init(kind: Kind, title: String, start: Date, minutes: Int = 60, alert: Int? = nil) {
        self.kind = kind
        self.title = title
        self.start = start
        self.minutes = minutes
        self.alert = alert
    }

    public var end: Date { start.addingTimeInterval(Double(minutes) * 60) }
    public var valid: Bool {
        !needsTime && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (1...1440).contains(minutes) && (0...10080).contains(alert ?? 0)
    }
}

public struct AgendaItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let interval: DateInterval
    public let allDay: Bool
    public let busy: Bool
    public let preparation: Bool

    public init(id: String, title: String, interval: DateInterval, allDay: Bool = false, busy: Bool = true, preparation: Bool = false) {
        self.id = id
        self.title = title
        self.interval = interval
        self.allDay = allDay
        self.busy = busy
        self.preparation = preparation
    }

    public func conflicts(with window: DateInterval) -> Bool {
        busy && interval.duration > 0 && interval.start < window.end && interval.end > window.start
    }

    public static func openings(in window: DateInterval, events: [AgendaItem], minutes: Int) -> [DateInterval] {
        guard minutes > 0 else { return [] }
        var result: [DateInterval] = []
        var cursor = window.start
        func appendGap(until end: Date) {
            if end.timeIntervalSince(cursor) >= Double(minutes) * 60 {
                result.append(DateInterval(start: cursor, end: end))
            }
        }
        for item in events.filter({ $0.conflicts(with: window) }).sorted(by: { $0.interval.start < $1.interval.start }) {
            appendGap(until: item.interval.start)
            cursor = max(cursor, item.interval.end)
        }
        appendGap(until: window.end)
        return result
    }
}

/// A small grammar for routine requests. Dates are resolved in the user's time zone.
/// Unknown requests can go to chat, whose output never enters this parser automatically.
public struct AssistantPlanner: Sendable {
    private let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    private static let day = #"(?:大后天|后天|明天|明日|今天|今日|今晚|明晚|今早|明早|(?:下|本|这)?(?:周|星期)[一二三四五六日天]|tomorrow|today)"#
    private static let absoluteDay = #"(?<![\d:：])(?:([0-9]{4})[-/年])?([0-9]{1,2})[月/-]([0-9]{1,2})(?:日|号)?(?![\d:：])"#
    private static let timeRange = #"(?<!\d)([0-9]{1,2})[:：]([0-9]{2})\s*[-–—~至到]\s*([0-9]{1,2})[:：]([0-9]{2})(?!\d)"#
    private static let period = #"(?:早上|上午|中午|下午|晚上|凌晨|morning|afternoon|evening)"#
    private static let number = #"[0-9零一二三四五六七八九十两]+"#
    private static let clock = #"(?<![0-9])("# + number + #")(?:[:：]([0-9]{2})|点(半|[0-9零一二三四五六七八九十两]+分?)?|\s*(am|pm)\b)"#
    private static let duration = #"((?:"# + number + #"个?半?|半)(?:小时|分钟)|(?:[0-9]+|an?|one)\s*(?:hours?|minutes?|mins?)\b)"#
    private static let advance = #"(?:提前|before by)\s*"# + duration

    private func number(_ value: String) -> Int? {
        if let n = Int(value) { return n }
        let digits = Array("零一二三四五六七八九")
        let parts = value.replacingOccurrences(of: "两", with: "二").components(separatedBy: "十")
        func digit(_ s: String) -> Int? { s.count == 1 ? digits.firstIndex(of: Character(s)) : nil }
        if parts.count == 1 { return digit(parts[0]) }
        guard parts.count == 2,
              let tens = parts[0].isEmpty ? 1 : digit(parts[0]),
              let units = parts[1].isEmpty ? 0 : digit(parts[1]) else { return nil }
        return tens * 10 + units
    }

    private func duration(_ value: String) -> Int? {
        let n = value.capture(Self.number)?.first.flatMap(number) ?? (value.hasPrefix("半") ? 0 : 1)
        guard (0...1440).contains(n) else { return nil }
        let minutes = value.has("小时|hour") ? n * 60 + (value.contains("半") ? 30 : 0) : n
        return (1...1440).contains(minutes) ? minutes : nil
    }

    private func date(_ day: String, now: Date) -> Date {
        var offset = 0
        if day.has("明|tomorrow") { offset = 1 }
        if day == "后天" { offset = 2 }
        if day == "大后天" { offset = 3 }
        if day.has("周|星期"), let last = day.last, let target = Array("一二三四五六日").firstIndex(of: last == "天" ? "日" : last) {
            let weekday = (calendar.component(.weekday, from: now) + 5) % 7
            offset = target - weekday
            if day.hasPrefix("下") || (offset < 0 && !day.has("本|这")) { offset += 7 }
        }
        return calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
    }

    private func absoluteDate(_ parts: [String], now: Date) -> Date? {
        guard let month = Int(parts[2]), let day = Int(parts[3]) else { return nil }
        let year = Int(parts[1]) ?? calendar.component(.year, from: now)
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.component(.month, from: date) == month, calendar.component(.day, from: date) == day else {
            return nil
        }
        return date
    }

    private static let invitation = #"邀请邮件|邮件邀请|邀请信|email invitation|invitation email"#

    /// Keep explicit follow-up details out of the title extraction prompt.
    func primaryRequest(_ text: String) -> String {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: "，,；;"))
        guard let first = clauses.first, hasDate(first), clauses.count > 1 else { return text }
        let main = clauses.prefix { clause in
            let lower = clause.lowercased()
            return !lower.has(Self.invitation) && !lower.has(Self.advance)
        }
        return main.isEmpty || main.count == clauses.count ? text : main.joined(separator: "，")
    }

    func hasDate(_ input: String) -> Bool {
        input.lowercased().has(Self.day) || input.has(Self.absoluteDay)
    }

    func isAdjustment(_ input: String, to draft: ScheduleDraft?) -> Bool {
        guard let draft else { return false }
        let text = input.lowercased()
        return text.has("改到|改成|改为|往后|推迟|延后|往前|later|earlier") ||
            text.has(Self.advance) && !hasDate(text) ||
            draft.needsTime && text.has(Self.clock) && !hasDate(text)
    }

    public func plan(_ input: String, now: Date, draft: ScheduleDraft? = nil,
                     slot: DateInterval? = nil, slotMinutes: Int = 60, toolCall: AssistantToolCall? = nil) -> AssistantAction {
        guard input.utf8.count <= 16384 else { return .clarify }
        let original = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = original.lowercased().replacingOccurrences(of: "半个钟头", with: "半小时")
            .replacingOccurrences(of: "半钟头", with: "半小时")
        let tool = toolCall?.tool
        guard !text.isEmpty, tool != .weather else { return .clarify }
        if InboxRequest.recognizes(original), MailDraft.addressed(original) == nil { return .inbox }
        if text.has(#"邮件|回信|\b(e?mails?|reply)\b"#) {
            if text.has(#"查看|读取|搜索|总结|找出|查收|查一下|最近|read |summari[sz]e|search |list "#) || (text.has("find ") && !text.has(Self.invitation)) {
                return .inbox
            }
            if tool == nil, !text.has("提醒我|remind me") { return .mail(original) }
        }
        if text.has("取消|删除|不要|别帮|移除|cancel|delete") { return .clarify }
        // An explicit reminder must never cause an unrelated calendar lookup.
        if let tool, tool != .reminder, text.has("提醒我|提醒事项|记得|别忘|remind me"), !text.has(Self.advance) {
            guard case .review(let draft) = plan(original, now: now), draft.kind == .reminder else { return .clarify }
            return .review(draft)
        }
        if tool == .mail { return .mail(original) }
        if tool == .chat { return .conversation }
        let prep = tool == .prep || (tool == nil && text.has("会前|会议前|每场会|开会前|before each meeting|meeting prep")
            && text.has("准备|预留|提前|留|prep|before each meeting"))
        let advance = text.capture(Self.advance)
        let source = text.removing(Self.advance)
        let absolute = source.capture(Self.absoluteDay)
        let main = source.removing(Self.absoluteDay)
        let range = main.capture(Self.timeRange)
        let length = main.capture(Self.duration)?.first
        let minutes = length.flatMap(duration)
        let alarm = advance.flatMap { duration($0[1]) }
        if length != nil && minutes == nil || advance != nil && alarm == nil { return .clarify }
        let day = main.capture(Self.day)?.first ?? ""
        let impliedPeriod = switch day {
        case "今晚", "明晚": "晚上"
        case "今早", "明早": "早上"
        default: ""
        }
        let period = main.capture(Self.period)?.first ?? impliedPeriod
        if tool == nil, !prep, var d = draft, day.isEmpty, absolute == nil, !text.has("新建|另外|再建") {
            if let alarm, !main.has(Self.clock) {
                d.alert = alarm
                return .review(d)
            }
            if let minutes, text.has("往后|推迟|延后|往前|later|earlier") {
                d.start.addTimeInterval(Double(minutes) * (text.has("往前|earlier") ? -60 : 60))
                return .review(d)
            }
        }
        let reminder = tool == .reminder || (tool == nil && main.has(#"提醒我|提醒事项|记得|别忘了|别忘|remind"#) && advance == nil)
        let clock = main.capture(Self.clock)
        let conditional = main.has("有空就|有空的话|没冲突|没有冲突|如果有空|有的话|if free")
        let query = main.has(#"有空|空闲|空档|空余|有时间|冲突|空出|free|available|availability"#) && !conditional
        let create = main.has(#"安排|添加|加入|新建|创建|预约|订个|schedule |book |create |add "#)
        let agenda = main.has(#"日程|日历|安排|会议|开会|有.*会|agenda|calendar|meetings|my schedule"#)
        guard tool != nil || prep || query || create || reminder || agenda || clock != nil || conditional else { return .conversation }
        if main.removing(Self.timeRange).has(#"[0-9]+[年月日号]|[0-9]+[-/][0-9]+|下下周|下周末|下个月|周末|(?:下|本|这)周(?![一二三四五六日天])"#) ||
            main.matchCount(Self.day) + source.matchCount(Self.absoluteDay) > 1 ||
            main.matchCount(Self.clock) > (range == nil ? 1 : 2) ||
            (range != nil && (minutes != nil || !period.isEmpty)) {
            return .clarify
        }
        let base: Date
        if let absolute {
            guard let explicit = absoluteDate(absolute, now: now) else { return .clarify }
            base = explicit
        } else if day.isEmpty, let draft, main.has("改到|改成|改为") || draft.needsTime {
            base = calendar.startOfDay(for: draft.start)
        } else {
            base = date(day, now: now)
        }
        func at(_ hour: Int, _ minute: Int = 0) -> Date? {
            guard (0...23).contains(hour), (0...59).contains(minute),
                  let value = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base,
                                            matchingPolicy: .strict),
                  calendar.isDate(value, inSameDayAs: base) else { return nil }
            return value
        }
        var time: Date?
        if let clock {
            guard var hour = number(clock[1]) else { return .clarify }
            let minuteText = (clock[2] + clock[3]).replacingOccurrences(of: "分", with: "")
            let minute = minuteText == "半" ? 30 : (minuteText.isEmpty ? 0 : number(minuteText))
            if (period.has("下午|晚上|afternoon|evening") || clock[4] == "pm") && hour < 12 { hour += 12 }
            if period == "中午" && (1...5).contains(hour) { hour += 12 }
            if (clock[4] == "am" || period == "凌晨") && hour == 12 { hour = 0 }
            guard let minute, let value = at(hour, minute) else { return .clarify }
            time = value
        }

        var requestedMinutes = minutes
        if let range {
            guard let time, let hour = Int(range[3]), let minute = Int(range[4]),
                  let finish = at(hour, minute), finish > time else { return .clarify }
            requestedMinutes = Int(finish.timeIntervalSince(time) / 60)
        }
        let bounds: (Int, Int) = switch period {
        case "早上", "上午", "morning": (8, 12)
        case "中午": (12, 14)
        case "下午", "afternoon": (13, 18)
        case "晚上", "evening": (18, 22)
        case "凌晨": (0, 6)
        default: (9, 18)
        }
        guard let start = at(bounds.0), let end = at(bounds.1) else { return .clarify }
        if prep {
            let lead = minutes ?? alarm ?? 30
            guard lead <= 180, time == nil, minutes == nil || alarm == nil,
                  let dayWindow = calendar.dateInterval(of: .day, for: base) else { return .clarify }
            return .preparation(period.isEmpty ? dayWindow : DateInterval(start: start, end: end), minutes: lead)
        }
        if tool == .free || tool == .block || (tool == nil && query) {
            let from = time ?? max(start, Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970 / 60) * 60))
            let to = time?.addingTimeInterval(Double(requestedMinutes ?? 60) * 60) ?? end
            guard from < to else { return .clarify }
            let window = DateInterval(start: from, end: to)
            if tool == .block, let title = toolCall?.title {
                var subject = title
                for pattern in [Self.absoluteDay, Self.day, Self.period, Self.clock, Self.duration,
                                #"^(?:帮我|看看|有没有|如果有就|如果有|有就|安排|抽空|抽|找时间|找个时间|找|的|[\s，,])+"#] {
                    subject = subject.removing("(?i)" + pattern)
                }
                guard !subject.isEmpty, original.contains(subject) else { return .clarify }
                return .reserve(window, minutes: requestedMinutes ?? 60, title: subject,
                                alert: alarm, invitation: text.has(Self.invitation))
            }
            return .availability(window, minutes: requestedMinutes ?? 60)
        }
        if tool == nil, let time, let draft, (main.has("改到|改成|改为") || (draft.needsTime && !create && !reminder && !agenda)) {
            var changed = draft
            changed.start = time
            changed.needsTime = false
            changed.minutes = requestedMinutes ?? draft.minutes
            return .review(changed)
        }
        let asking = text.has("什么|哪些|几个|多少|查看|查询|看看|有无|有没有|有会吗|what|show|my schedule|[？?]")
        let agendaQuery = time == nil ? (!create || asking) : (!create && asking)
        if tool == .agenda || (tool == nil && !reminder && !conditional && agenda && agendaQuery) {
            if let time {
                return .agenda(DateInterval(start: time, duration: Double(requestedMinutes ?? 60) * 60))
            }
            if !period.isEmpty { return .agenda(DateInterval(start: start, end: end)) }
            guard let window = calendar.dateInterval(of: .day, for: base) else { return .clarify }
            return .agenda(window)
        }
        let selected = day.isEmpty && period.isEmpty && time == nil && absolute == nil ? slot : nil
        let duration = requestedMinutes ?? (selected != nil ? slotMinutes : 60)
        if let selected, selected.duration < Double(duration) * 60 { return .clarify }
        var title = original
        for pattern in [Self.advance, Self.absoluteDay, Self.timeRange, Self.day, Self.period, Self.clock, Self.duration,
                        #"^(?:请|帮我|那就|改到|改成|改为|再|给我|一个|个|的|一下|安排|创建|新建|添加|加入日历|提醒我|提醒事项|记得|别忘了|别忘|有空就|有空的话|如果有空|没冲突|有的话|就|的话|没有冲突|[\s，,。:：]+|(?:please|schedule|book|add|create|a|an|remind me to|at|for|if free)\b)+"#] {
            title = title.removing("(?i)" + pattern)
        }
        title = title.removing(#"(?i)(?:\s+\b(?:at|for|on)\b)+\s*$"#)
        title = title.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let extracted = toolCall?.title.flatMap { candidate -> String? in
            if candidate.lowercased().has(Self.day) || candidate.has(Self.clock) || candidate.has(Self.absoluteDay) { return nil }
            return candidate
        }
        var d = ScheduleDraft(kind: reminder ? .reminder : .event, title: extracted ?? title,
                              start: time ?? selected?.start ?? start, minutes: duration, alert: alarm)
        d.invitation = !reminder && text.has(Self.invitation)
        d.needsTime = time == nil && selected == nil
        d.requiresFreeTime = conditional || selected != nil
        return .review(d)
    }
}

private extension String {
    func has(_ pattern: String) -> Bool { range(of: pattern, options: .regularExpression) != nil }

    func removing(_ pattern: String) -> String {
        replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    func matchCount(_ pattern: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return regex.numberOfMatches(in: self, range: NSRange(startIndex..., in: self))
    }

    func capture(_ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: self).map { String(self[$0]) } ?? ""
        }
    }
}
