import Foundation

/// A proposed handoff. Only the review UI can open an app or present the picker.
public struct SystemRequest: Equatable, Sendable {
    public enum Action: String, Sendable {
        case search, drive, walk, transit, contact, shortcut

        public var isMap: Bool { self != .contact && self != .shortcut }
    }

    public let action: Action
    public let target: String
    public let origin: String
    public let modelSelected: Bool

    private init(_ action: Action, _ target: String, from origin: String = "", modelSelected: Bool = false) {
        self.action = action
        self.target = target
        self.origin = origin
        self.modelSelected = modelSelected
    }

    private static func safe(_ value: String) -> Bool {
        value.utf8.count <= 512 && !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
    }

    /// Bound the tool scope and keep destination and shortcut names verbatim.
    static func parse(_ input: String) -> Self? {
        guard safe(input), AssistantToolCall.eligible(input) else { return nil }
        let text = input.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "。？！?!")))
            .replacing(#/(?i)^(?:请|麻烦)?(?:帮我|给我|为我|帮忙)?\s*(?:please\s+)?/#, with: "")
        guard text.firstMatch(of: #/(?i)提醒|叫我|记得|挤出|抽空|日程|日历|翻译|别忘|安排|不要|发邮件|然后|如果|[；;]|\b(remind|translate|schedule|don't|then)\b/#) == nil else { return nil }
        func clean(_ value: Substring) -> String {
            value.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "，,:：“”「」\"")))
        }
        if let m = text.wholeMatch(of: #/(?i)(?:打开)?(?:快捷指令|shortcuts)|(?:运行|执行|启动)(?:我的)?快捷指令(.*)|run (?:the )?shortcut (.+)|(?:运行|执行|启动)(.+?)快捷指令/#) {
            return Self(.shortcut, clean(m.1 ?? m.2 ?? m.3 ?? ""))
        }
        if let m = text.wholeMatch(of: #/(?i)(?:(?:打开|查找|查询|查一下|查|找)?(?:通讯录|联系人)|(?:find )?contacts?\b|call\b)(.*)/#) {
            return Self(.contact, clean(m.1))
        }
        if let m = text.wholeMatch(of: #/(?:给|拨打)(.{1,24}?)(?:打个?电话|拨电话)/#) {
            return Self(.contact, clean(m.1))
        }
        if let m = text.wholeMatch(of: #/(?:查找|查询|查一下|查|找)?(.{1,24}?)的(?:手机号码?|电话号码?|联系方式|邮箱)(?:是多少|是什么)?/#) {
            return Self(.contact, clean(m.1))
        }
        if text.wholeMatch(of: #/(?i)(?:打开)?(?:苹果|Apple )?地图(?:导航)?|maps & directions/#) != nil {
            return Self(.search, "")
        }
        if let m = text.wholeMatch(of: #/(?i)(?:在地图上搜(?:索|一下)?|地图搜索|搜一下|搜索|查找|找一下|找找|找|search maps for |find |show me )(.*)/#),
           text.firstMatch(of: #/(?i)地图|附近|周边|nearby|near me|on maps|search maps for/#) != nil {
            return Self(.search, clean(m.1).replacing(#/(?i) on maps$/#, with: ""))
        }
        if text.firstMatch(of: #/^(附近|周边)/#) != nil, !WeatherQuery.direct(text) {
            return Self(.search, text)
        }
        if let m = text.wholeMatch(of: #/(?i)(?:导航到|带我去|navigate to )(.+?)(?:，|,|\s)+(?:我想|我要|用|by )?(?:绿色出行|公共交通|不坐车|徒步|on foot|public transport)/#) {
            return Self(.drive, clean(m.1))
        }
        let mode: Action
        if text.firstMatch(of: #/(?i)步行|走路|\bwalk(?:ing)?\b/#) != nil { mode = .walk }
        else if text.firstMatch(of: #/(?i)公交|地铁|\b(transit|bus|subway)\b/#) != nil { mode = .transit }
        else { mode = .drive }
        if let m = text.wholeMatch(of: #/从(.+?)到(.+?)(?:怎么走|怎么去|的路线|的公交路线|的步行路线)/#) {
            return Self(mode, clean(m.2), from: clean(m.1))
        }
        if let m = text.wholeMatch(of: #/(?i)(?:(?:怎么|如何)?(?:步行|走路|驾车|开车|乘公交|坐公交|坐地铁|乘地铁|公交)?(?:导航到?|带我去|带我到|去往|去|到)|(?:navigate|drive|walk|take me|(?:walking |driving |transit )?directions) to )(.+?)(?:怎么走|怎么去|的路线)?/#),
           text.firstMatch(of: #/^(?:去|到)(?!.*(?:怎么走|怎么去|的路线)$)/#) == nil {
            return Self(mode, clean(m.1))
        }
        if let m = text.wholeMatch(of: #/(.{1,48}?)怎么走/#) {
            return Self(mode, clean(m.1))
        }
        return nil
    }

    static func decode(_ reply: String) -> Action? {
        guard reply.utf8.count <= 128,
              let result = reply.wholeMatch(of: #/\s*\{\s*"tool"\s*:\s*"([a-z]+)"\s*\}\s*/#) else { return nil }
        return Action(rawValue: String(result.1))
    }

    func selecting(_ choice: Action?, for text: String) -> Self {
        // A model can refine travel mode, never change the app or rewrite a name.
        let flexible = action == .drive && text.firstMatch(of: #/(?i)绿色出行|公共交通|不坐车|徒步|\b(on foot|public transport)\b/#) != nil
        guard let choice, choice == action || (flexible && (choice == .walk || choice == .transit)) else { return self }
        return Self(choice, target, from: origin, modelSelected: true)
    }

    public static func link(_ action: Action, target: String, origin: String = "") -> URL? {
        guard safe(target), safe(origin) else { return nil }
        let name = target.trimmingCharacters(in: .whitespaces)
        let start = origin.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, action != .contact else { return nil }
        var parts = URLComponents()
        if action == .shortcut {
            parts.scheme = "shortcuts"
            parts.host = "run-shortcut"
            parts.queryItems = [URLQueryItem(name: "name", value: name)]
        } else {
            parts.scheme = "https"
            parts.host = "maps.apple.com"
            parts.path = "/"
            if action == .search {
                parts.queryItems = [URLQueryItem(name: "q", value: name)]
            } else {
                var items = [URLQueryItem(name: "daddr", value: name),
                             URLQueryItem(name: "dirflg", value: action == .walk ? "w" : action == .transit ? "r" : "d")]
                if !start.isEmpty { items.append(URLQueryItem(name: "saddr", value: start)) }
                parts.queryItems = items
            }
        }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

extension SystemRequest {
    /// Keep extensions and service codes visible for copying, never dial them.
    public static func phoneLink(_ number: String) -> URL? {
        let digits = number.filter { !" ()-.\u{00A0}\u{202F}".contains($0) }
        guard digits.wholeMatch(of: #/\+?[0-9]{3,15}/#) != nil else { return nil }
        return URL(string: "tel:" + digits)
    }
}
