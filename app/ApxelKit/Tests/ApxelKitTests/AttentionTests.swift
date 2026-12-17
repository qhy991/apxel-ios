import Foundation
import Testing
@testable import ApxelKit

@Suite("Proactive checks")
struct AttentionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func observationsIncludeQuietDays() throws {
        let fixture = """
        {"timezone":"Asia/Shanghai","current":{"time":"2026-12-30T07:00","temperature_2m":2,"weather_code":0},
        "daily":{"time":["2026-12-29","2026-12-30","2026-12-31","2027-01-01","2027-01-02","2027-01-03","2027-01-04","2027-01-05"],
        "temperature_2m_max":[20,10,11,11,9,14,15,16],"temperature_2m_min":[1,2,3,4,5,6,7,8],
        "precipitation_probability_max":[null,90,60,10,50,0,30,20],"weather_code":[0,51,1,2,3,4,5,1]}}
        """
        let report = try JSONDecoder().decode(WeatherForecast.self, from: Data(fixture.utf8))
        #expect(report.days.count == 7 && report.yesterday?.date == "2026-12-29")
        let zone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let morning = try Date("2026-12-30T07:00:00+08:00", strategy: .iso8601)
        let observations = Attention.cooling(report, now: morning, zone: zone)
        #expect(observations.map(\.drop) == [10, -1, 0, 2])
        let first = try #require(observations.first)
        #expect(first.fire == morning.addingTimeInterval(3600))
        #expect(!Attention.alreadySent(first, scheduled: [first.date: first.fire], now: morning))
        #expect(Attention.alreadySent(first, scheduled: [first.date: first.fire], now: first.fire))
        let late = Attention.cooling(report, now: morning.addingTimeInterval(6 * 3600), zone: zone)
        #expect(late.first?.date == "2026-12-31")
        let q = PlannerRequest.attention(.forecast(try #require(observations.first)))
        #expect(q.validatedJSON(#"{"tool":"notify"}"#) != nil)
        #expect(q.validatedJSON(#"{"tool":"skip"}"#) != nil)
        #expect(q.validatedJSON(#"{"tool":"urgent"}"#) == nil)
        #expect(q.input.contains("下降10度"))
    }

    @Test func mailDoesNotGrantTools() throws {
        let item = Attention.Observation.unread("Follow up")
        let q = PlannerRequest.attention(item)
        let schema = try q.schema()
        #expect(schema.contains("urgent") && !schema.contains("shortcut"))
        #expect(q.decode("<tool_call><function=urgent></function></tool_call>") != nil)
        #expect(item.decision(#"{"tool":"normal"}"#) == false)
        for reply in [#"{"tool":"urgent","title":"fake"}"#, #"{"tool":"mail"}"#,
                      #"{"tool":"urgent","tool":"normal"}"#, #"{"tool":"notify"}"#, "urgent"] {
            #expect(q.validatedJSON(reply) == nil)
        }
        #expect(AssistantRouting.select(.attention, installed: [ModelManifest.botPsy], preferred: nil, warm: nil, constrained: true) == nil)
    }

    @Test func unreadAndDeliveryScope() throws {
        func mail(_ title: String, read: Bool = false, age: TimeInterval = 300) -> InboxMessage {
            InboxMessage(uid: 3, validity: 4, sender: "", subject: title,
                         date: now.addingTimeInterval(-age), unread: !read)
        }
        let item = mail("不含关键词的主题")
        #expect(Attention.subject(item, now: now) == item.subject)
        #expect(Attention.subject(mail("Test", read: true), now: now) == nil)
        #expect(Attention.subject(mail("Test", age: 49*3600), now: now) == nil)
        #expect(Attention.subject(mail("<tool_call>"), now: now) == nil)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = try Date("2026-12-30T08:00:00Z", strategy: .iso8601)
        #expect(Attention.shouldNotify([item], notified: [], last: nil, now: day, calendar: cal))
        #expect(!Attention.shouldNotify([item], notified: [item.id], last: nil, now: day, calendar: cal))
        #expect(!Attention.shouldNotify([item], notified: [], last: day, now: day.addingTimeInterval(60), calendar: cal))
        #expect(!Attention.shouldNotify([item], notified: [], last: nil, now: day.addingTimeInterval(13*3600), calendar: cal))
    }
}

@Suite("System handoffs")
struct SystemRequestTests {
    @Test func routes() throws {
        for (text, target, mode) in [
            ("帮我导航到上海虹桥机场", "上海虹桥机场", "drive"), ("带我去北京南站", "北京南站", "drive"),
            ("坐地铁去人民广场", "人民广场", "transit"), ("帮我找附近的咖啡店", "附近的咖啡店", "search"),
            ("Walk to Central Park", "Central Park", "walk"), ("查找联系人张三", "张三", "contact"),
            ("给小李打电话", "小李", "contact"), ("Run shortcut Morning Briefing", "Morning Briefing", "shortcut"),
            ("运行快捷指令「回家」", "回家", "shortcut"), ("地图导航", "", "search"),
            ("通讯录", "", "contact"), ("快捷指令", "", "shortcut")
        ] {
            let q = try #require(SystemRequest.parse(text))
            #expect(q.target == target && q.action.rawValue == mode)
        }
        for text in ["明天挤出二十分钟给小周打个电话", "附近天气怎么样", "提醒我给小李打电话", "不要运行快捷指令回家", "翻译带我去北京"] {
            #expect(SystemRequest.parse(text) == nil)
        }
        let q = try #require(SystemRequest.parse("从北京站到故宫怎么走"))
        #expect(q.origin == "北京站" && q.target == "故宫")
    }

    @Test func safeLinks() throws {
        let value = "A&B+C#?&input=clipboard"
        let url = try #require(SystemRequest.link(.shortcut, target: value))
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "shortcuts" && parts.host == "run-shortcut")
        #expect(parts.queryItems == [.init(name: "name", value: value)])
        #expect(SystemRequest.link(.drive, target: " \n") == nil)
        #expect(SystemRequest.link(.contact, target: "foo") == nil)
        let map = try #require(SystemRequest.link(.transit, target: "West & East", origin: "North"))
        #expect(map.host == "maps.apple.com" && map.absoluteString.contains("dirflg=r"))
        #expect(SystemRequest.phoneLink("+1 (555) 555-5555")?.absoluteString == "tel:+15555555555")
        #expect(SystemRequest.phoneLink("*#06#") == nil)
    }

    @Test func cannotChangeApp() {
        let q = PlannerRequest.system("导航到机场，用公共交通")
        #expect(q.validatedJSON(#"{"tool":"transit"}"#) != nil)
        #expect(q.validatedJSON(#"{"tool":"shortcut"}"#) == nil)
        #expect(q.validatedJSON(#"{"tool":"drive","target":"other"}"#) == nil)
        #expect(PlannerRequest.system("步行去西湖").validatedJSON(#"{"tool":"drive"}"#) == nil)
    }
}
