import Foundation

/// Bounded observations and delivery constraints. Only a validated model call can propose an alert.
public enum Attention {
    public enum Observation: Sendable {
        case forecast(Cooling)
        case unread(String)

        var input: String {
            switch self {
            case .forecast(let day):
                let delta = day.drop > 0 ? "下降\(day.drop)度" : day.drop < 0 ? "上升\(-day.drop)度" : "没有变化"
                return "请按天气变化调用工具。例：下降2度→skip；下降10度→notify；上升3度→skip。天气预报：昨天最高\(day.high + day.drop)度，今天最高\(day.high)度，\(delta)。"
            case .unread(let title):
                return "我需要跟进这封邮件吗？" + title
            }
        }

        public func decision(_ reply: String) -> Bool? {
            guard reply.utf8.count <= 100,
                  let match = reply.wholeMatch(of: #/\s*\{\s*"tool"\s*:\s*"([a-z]+)"\s*\}\s*/#) else { return nil }
            switch (self, match.1) {
            case (.forecast, "notify"), (.unread, "urgent"): return true
            case (.forecast, "skip"), (.unread, "normal"): return false
            default: return nil
            }
        }
    }

    public struct Cooling: Equatable, Sendable {
        public let date: String
        public let fire: Date
        public let drop: Int
        public let high: Int
    }

    /// Use the phone's morning for each forecast date. Catch up until noon on the day itself.
    public static func cooling(_ forecast: WeatherForecast, now: Date, zone: TimeZone = .current) -> [Cooling] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd"
        var prior = forecast.yesterday
        var alerts: [Cooling] = []
        for day in forecast.days.prefix(4) {
            defer { prior = day }
            guard let previous = prior, let midnight = formatter.date(from: day.date),
                  let yesterday = calendar.date(byAdding: .day, value: -1, to: midnight),
                  formatter.string(from: yesterday) == previous.date,
                  let eight = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: midnight),
                  let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: midnight),
                  now < noon, (-100...80).contains(day.high), (-100...80).contains(previous.high) else { continue }
            alerts.append(Cooling(date: day.date, fire: max(now, eight),
                                  drop: Int(previous.high.rounded()) - Int(day.high.rounded()), high: Int(day.high.rounded())))
        }
        return alerts
    }

    public static func subject(_ item: InboxMessage, now: Date) -> String? {
        guard item.unread, let date = item.date, (0...48 * 3600).contains(now.timeIntervalSince(date)) else { return nil }
        let title = String(item.subject.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard AssistantToolCall.eligible(title), !title.contains("<"), !title.contains(">"),
              !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return title
    }

    public static func alreadySent(_ day: Cooling, scheduled: [String: Date], now: Date) -> Bool {
        scheduled[day.date].map { $0 <= now } ?? false
    }

    public static func shouldNotify(_ messages: [InboxMessage], notified: Set<String>, last: Date?,
                                    now: Date, calendar: Calendar = .current) -> Bool {
        guard (8..<21).contains(calendar.component(.hour, from: now)),
              last.map({ now.timeIntervalSince($0) >= 4 * 3600 }) ?? true else { return false }
        return messages.contains { !notified.contains($0.id) }
    }
}
