import Foundation
import Testing
@testable import ApxelKit

@Suite("Weather")
struct WeatherTests {
    @Test func placeAndDay() {
        for (text, city, day) in [
            ("明天上海会下雨吗？", "上海", 1), ("请帮我查一下北京今天的天气", "北京", 0),
            ("后天杭州会下雪吗", "杭州", 2), ("What's the weather in San Francisco tomorrow?", "San Francisco", 1),
            ("广州未来七天天气", "广州", 0)
        ] {
            let q = WeatherQuery(text)
            #expect(WeatherQuery.direct(text))
            #expect(q.city == city && q.day == day)
        }
        #expect(WeatherQuery("广州未来七天天气").week)
        #expect(WeatherQuery("打开系统天气").openApp)
        #expect(WeatherQuery("我这里的天气").local)
        for text in ["今天天气怎么样", "明天会不会下雨", "出门要带伞吗", "天气预报", "明天需要带伞吗"] {
            #expect(WeatherQuery(text).city == nil)
        }
    }

    @Test func scope() throws {
        for text in ["明早八点提醒我带伞", "写邮件说北京今天下雨", "把今天天气怎么样翻译成英文", "不要查天气", "明天的日程"] {
            let request = PlannerRequest.schedule(text)
            #expect(try !request.schema().contains("weather"))
            #expect(request.validatedJSON(#"{"tool":"weather"}"#) == nil)
        }
        let q = PlannerRequest.schedule("明天会下雨吗？")
        #expect(try q.schema().contains("weather"))
        #expect(q.validatedJSON(#"{"tool":"weather","title":"明天"}"#) == nil)
        #expect(q.decode("<tool_call><function=weather></function></tool_call>") != nil)
    }

    @Test func requestOnlyIncludesCoarseCoordinates() throws {
        let url = try WeatherService.forecastURL(WeatherPlace(name: "private text", latitude: 31.2317, longitude: 121.479))
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "https" && parts.host == "api.open-meteo.com")
        let values = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(values["latitude"] == "31.2" && values["longitude"] == "121.5")
        #expect(!url.absoluteString.contains("private"))
        #expect(throws: WeatherService.Failure.self) {
            try WeatherService.forecastURL(WeatherPlace(name: "bad", latitude: 130, longitude: 1))
        }
    }

    @Test func responseValidation() throws {
        let fixture = """
        {"timezone":"Asia/Shanghai","current":{"time":"2026-12-30T22:00","temperature_2m":2,"weather_code":0},
        "daily":{"time":["2026-12-30","2026-12-31","2027-01-01","2027-01-02","2027-01-03","2027-01-04","2027-01-05"],
        "temperature_2m_max":[10,11,12,13,14,15,16],"temperature_2m_min":[1,2,3,4,5,6,7],
        "precipitation_probability_max":[null,90,60,10,50,0,30],"weather_code":[0,51,1,2,3,4,5]}}
        """
        let report = try JSONDecoder().decode(WeatherForecast.self, from: Data(fixture.utf8))
        #expect(report.days[0].rain == nil)
        #expect(report.days[1].rain == 90 && report.days[2].date == "2027-01-01")
        for replacement in ["", "103,", "-1,"] {
            let bad = fixture.replacingOccurrences(of: "90,", with: replacement)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(WeatherForecast.self, from: Data(bad.utf8)) }
        }
    }
}
