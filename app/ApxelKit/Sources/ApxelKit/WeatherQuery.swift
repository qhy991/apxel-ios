import Foundation

/// A forecast proposal never contains coordinates or a URL. The user chooses
/// the location on the weather card before the first network request.
public struct WeatherQuery: Equatable, Sendable {
    public let city: String?
    public let day: Int
    public let week: Bool
    public let local: Bool
    public let openApp: Bool

    private static func candidate(_ text: String) -> Bool {
        guard text.utf8.count <= 512 else { return false }
        return text.lowercased().range(of: #"天气|天氣|气温|氣溫|温度|下雨|有雨|降雨|降水|下雪|风力|风大|刮风|带伞|冷不冷|热不热|几度|多少度|\b(weather|forecast|temperature|rain(?:ing|y)?|snow(?:ing)?|umbrella|windy)\b"#, options: .regularExpression) != nil
    }

    public static func direct(_ text: String) -> Bool {
        candidate(text) && text.lowercased().range(of: #"提醒|叫我|记得|别忘|翻译|解释|为什么|写|邮件|日历|日程|安排|取消|不要|别查|如果|假如|发给|天气预报员|歌词|原理|\b(remind|translate|explain|why|write|email|schedule|cancel|don't|if)\b"#, options: .regularExpression) == nil
    }

    public init(_ text: String) {
        let input = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        func has(_ pattern: String) -> Bool { input.range(of: pattern, options: .regularExpression) != nil }
        local = has(#"当前位置|我这里|我这边|我这儿|当地|本地|附近|所在地|我所在|\b(here|near me|my location)\b"#)
        openApp = has(#"^(请|帮我|请帮我)?打开(系统|苹果)?天气(软件|应用|app)?$|^open (apple )?(the )?weather( app)?$"#)
        week = has(#"未来|一周|七天|7天|几天|周末|星期|周[一二三四五六日天]|week|next \d+ days"#)
        if has("大后天") { day = 3 }
        else if has("后天|day after tomorrow") { day = 2 }
        else if has("明天|明日|明早|明晚|tomorrow") { day = 1 }
        else { day = 0 }
        if openApp || local { city = nil; return }
        let cleaned = input.replacingOccurrences(of: #"请问|麻烦|帮我|请|能不能|告诉我|我想知道|看一下|查一下|查一查|查询|看看|查查|查|现在|今天|今日|今晚|今早|明天|明日|明早|明晚|大后天|后天|未来|这几天|最近|接下来|[一三五七137]天|一周|[0-9]+天|早上|上午|中午|下午|晚上|出门|的|[ ，,]"#, with: "", options: .regularExpression)
        if let match = cleaned.firstMatch(of: #/^([\p{Han}]{2,10}?)(?:天气|天氣|气温|氣溫|温度|会不会|会下|下雨|有雨|降雨|下雪|风力|风大|刮风|要不要|要带|需要带|冷不冷|热不热|几度|多少度)/#) {
            let name = String(match.1)
            city = ["会不会","会不","会有","是否","有没有","需不需要","要不要","需要","那里","有没","这里","预报","现在"].contains(name) ? nil : name
        } else if let match = input.firstMatch(of: #/\b(?:in|for) ([a-z][a-z .'-]{0,39}?)(?: today| tomorrow| this week|$)/#) {
            let name = String(match.1)
            city = ["tomorrow","today","this week"].contains(name) ? nil : name.capitalized
        } else { city = nil }
    }
}

public struct WeatherPlace: Decodable, Equatable, Sendable {
    public let name: String
    public let latitude: Double
    public let longitude: Double
    public let admin1: String?
    public let country: String?

    public init(name: String, latitude: Double, longitude: Double) {
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.admin1 = nil
        self.country = nil
    }
}

public struct WeatherForecast: Decodable, Sendable {
    public struct Current: Decodable, Sendable {
        public let time: String
        public let temperature_2m: Double
        public let weather_code: Int
    }
    public struct Day: Sendable, Identifiable {
        public var id: String { date }
        public let date: String
        public let low: Double
        public let high: Double
        public let rain: Int?
        public let code: Int
    }
    public let current: Current
    public let yesterday: Day?
    public let days: [Day]
    public let timezone: String

    private struct Daily: Decodable {
        let time: [String]
        let temperature_2m_min: [Double]
        let temperature_2m_max: [Double]
        let precipitation_probability_max: [Int?]
        let weather_code: [Int]
    }
    private enum Keys: String, CodingKey { case current, daily, timezone }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        current = try container.decode(Current.self, forKey: .current)
        timezone = try container.decode(String.self, forKey: .timezone)
        let d = try container.decode(Daily.self, forKey: .daily)
        let count = d.time.count
        guard (count == 7 || count == 8), Set(d.time).count == count, d.time == d.time.sorted(),
              current.time.hasPrefix(d.time[count - 7] + "T"),
              d.temperature_2m_min.count == count, d.temperature_2m_max.count == count,
              d.precipitation_probability_max.count == count, d.weather_code.count == count else {
            throw URLError(.cannotParseResponse)
        }
        let all = try d.time.indices.map { i in
            guard d.time[i].wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil,
                  d.temperature_2m_min[i] <= d.temperature_2m_max[i],
                  (0...100).contains(d.precipitation_probability_max[i] ?? 0) else {
                throw URLError(.cannotParseResponse)
            }
            return Day(date: d.time[i], low: d.temperature_2m_min[i], high: d.temperature_2m_max[i],
                       rain: d.precipitation_probability_max[i], code: d.weather_code[i])
        }
        yesterday = count == 8 ? all.first : nil
        days = Array(all.suffix(7))
    }
}

public enum WeatherService {
    public enum Failure: Error { case cityNotFound, badLocation }
    private struct Places: Decodable { let results: [WeatherPlace]? }

    static func forecastURL(_ place: WeatherPlace) throws -> URL {
        guard (-90...90).contains(place.latitude), (-180...180).contains(place.longitude) else {
            throw Failure.badLocation
        }
        // Round before leaving the device, including positions from Core Location.
        func coarse(_ value: Double) -> String { String((value * 10).rounded() / 10) }
        return URL(string: "https://api.open-meteo.com/v1/forecast")!.appending(queryItems: [
            .init(name: "latitude", value: coarse(place.latitude)),
            .init(name: "longitude", value: coarse(place.longitude)),
            .init(name: "current", value: "temperature_2m,weather_code"),
            .init(name: "daily", value: "temperature_2m_max,temperature_2m_min,weather_code,precipitation_probability_max"),
            .init(name: "timezone", value: "auto"), .init(name: "forecast_days", value: "7")
        ])
    }

    public static func search(_ city: String, chinese: Bool) async throws -> WeatherPlace {
        let name = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.wholeMatch(of: #/[\p{L}][\p{L}\p{M} .'-]{1,47}/#) != nil else { throw Failure.cityNotFound }
        let url = URL(string: "https://geocoding-api.open-meteo.com/v1/search")!.appending(queryItems: [
            .init(name: "name", value: name), .init(name: "language", value: chinese ? "zh" : "en"),
            .init(name: "count", value: "1")
        ])
        let places: Places = try await fetch(url)
        guard let place = places.results?.first else { throw Failure.cityNotFound }
        return place
    }

    public static func forecast(_ place: WeatherPlace, includeYesterday: Bool = false) async throws -> WeatherForecast {
        var url = try forecastURL(place)
        if includeYesterday { url.append(queryItems: [.init(name: "past_days", value: "1")]) }
        return try await fetch(url)
    }

    private static func fetch<T: Decodable & Sendable>(_ url: URL) async throws -> T {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 12))
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 65536 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
