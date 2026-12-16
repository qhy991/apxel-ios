import CryptoKit
import Foundation

public struct Expense: Codable, Identifiable, Sendable, Equatable {
    public enum Category: String, Codable, CaseIterable, Sendable {
        case dining, travel, shopping, health, bills, other
    }
    public let id: UUID
    public let date: Date
    public let merchant: String
    public var cents: Int
    public var category: Category
    public var pending: Bool
    fileprivate let reference: String?
}

public struct ReceiptLine: Sendable {
    public let text: String
    public let confidence: Float

    public let verifiedDigits: Bool

    public init(_ text: String, confidence: Float = 1, verifiedDigits: Bool = false) {
        self.verifiedDigits = verifiedDigits
        self.text = text.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.confidence = confidence
    }
}

private func digest(_ string: String) -> String {
    Data(SHA256.hash(data: Data(string.utf8))).base64EncodedString()
}

public enum ReceiptStatus: String, Codable, Sendable {
    case logged, pending, duplicate, noText, noPayment, noAmount, excluded, missingStatus, unclearStatus
}

public struct ExpenseBook: Codable, Sendable {
    public private(set) var lastStatus: ReceiptStatus?
    public private(set) var lastScreenshot: Date?
    private var skipped: [String: Int]?
    private var legacyRetry: Set<String>?
    private static let readerVersion = 4
    public private(set) var entries: [Expense] = []
    private var processed: Set<String> = []
    private var references: Set<String> = []

    public init() {}

    public func hasProcessed(_ asset: String, at date: Date = .distantPast, now: Date = Date()) -> Bool {
        let key = digest(asset)
        if let version = skipped?[key] { return version >= Self.readerVersion }
        if legacyRetry?.contains(key) == true, date >= now.addingTimeInterval(-1800) { return false }
        return processed.contains(key)
    }

    // Older books recorded no outcome per asset. Retry only recent screenshots in an empty
    // legacy ledger. Preserve all existing transactions and deduplication markers.
    public mutating func prepareForScan() {
        guard skipped == nil else { return }
        if entries.isEmpty && references.isEmpty && !processed.isEmpty { legacyRetry = processed }
        skipped = [:]
    }

    /// A failed read is retried on a parser upgrade, never repeatedly within one scan.
    @discardableResult
    public mutating func ingest(_ lines: [ReceiptLine], asset: String, date: Date, visualAnswer: String? = nil) -> ReceiptStatus {
        prepareForScan()
        let key = digest(asset)
        guard !hasProcessed(asset, at: date) else { return .duplicate }
        legacyRetry?.remove(key)
        var status = ReceiptStatus.noPayment
        defer {
            if date >= (lastScreenshot ?? .distantPast) {
                lastStatus = status
                lastScreenshot = date
            }
        }
        guard var expense = ReceiptReader.read(lines, date: date, status: &status, visualAnswer: visualAnswer) else {
            skipped?[key] = Self.readerVersion
            return status
        }
        skipped?[key] = nil
        processed.insert(key)
        if let reference = expense.reference, !references.insert(reference).inserted {
            status = .duplicate
            return status
        }
        if entries.contains(where: {
            ($0.merchant == expense.merchant || $0.merchant.isEmpty || expense.merchant.isEmpty) &&
            $0.cents == expense.cents &&
            ($0.reference == nil || expense.reference == nil) && abs($0.date.timeIntervalSince(date)) < 120
        }) {
            expense.pending = true
        }
        entries.append(expense)
        status = expense.pending ? .pending : .logged
        return status
    }

    public mutating func update(_ expense: Expense) {
        guard let index = entries.firstIndex(where: { $0.id == expense.id }),
              (1...99_999_999).contains(expense.cents) else { return }
        entries[index] = expense
    }

    public mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public func total(in interval: DateInterval) -> Int {
        entries.reduce(0) {
            $0 + (!$1.pending && $1.date >= interval.start && $1.date < interval.end ? $1.cents : 0)
        }
    }
}

public enum ReceiptReader {
    // The second pass can corroborate digits, but cannot invent a payment status or currency.
    public static func sameAmount(_ first: String, _ second: String) -> Bool {
        func numericPart(_ text: String) -> String? {
            let compact = text.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: " ", with: "")
            guard let range = compact.range(of: #"(?<![0-9.,])[0-9]+(?:,[0-9]{3})*\.[0-9]{2}(?![0-9])"#,
                                            options: .regularExpression) else { return nil }
            let rest = compact.replacingCharacters(in: range, with: "")
            guard !rest.contains(where: \.isNumber) else { return nil }
            return String(compact[range]).replacingOccurrences(of: ",", with: "")
        }
        guard let number = numericPart(first) else { return false }
        return number == numericPart(second)
    }

    private static func category(_ merchant: String) -> Expense.Category {
        for (kind, pattern) in [
            (Expense.Category.dining, "餐|咖啡|茶饮|奶茶|面馆|外卖|美团|饿了么|瑞幸|星巴克|麦当劳|肯德基|烧烤|饭店|食堂|coffee|restaurant"),
            (.travel, "出行|地铁|公交|单车|停车|加油|铁路|航空|出租|滴滴|打车|酒店|12306|taxi"),
            (.health, "医院|药房|药店|诊所|健康|医疗"),
            (.bills, "水费|电费|话费|燃气|电信|联通|移动通信|物业"),
            (.shopping, "超市|商店|便利店|商城|京东|淘宝|拼多多|天猫|商场|百货|盒马|shop")
        ] where merchant.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return kind
        }
        return .other
    }

    static func visualCents(_ answer: String) -> Int? {
        let value = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = value.wholeMatch(of: /[¥￥]? *([0-9]{1,6})\.([0-9]{2})/),
              let whole = Int(match.1), let part = Int(match.2) else { return nil }
        return whole * 100 + part
    }

    public enum FollowUp: Sendable {
        case finish, recoverText, verifyDigits
    }

    /// Extra OCR can recover missing evidence, but must never override an exclusion.
    public static func followUp(_ lines: [ReceiptLine], date: Date) -> FollowUp {
        var status = ReceiptStatus.noPayment
        if let expense = read(lines, date: date, status: &status) {
            return expense.pending ? .verifyDigits : .finish
        }
        return status == .excluded ? .finish : .recoverText
    }

    public static func read(_ raw: [ReceiptLine], date: Date) -> Expense? {
        var status = ReceiptStatus.noPayment
        return read(raw, date: date, status: &status)
    }

    fileprivate static func read(_ raw: [ReceiptLine], date: Date, status: inout ReceiptStatus, visualAnswer: String? = nil) -> Expense? {
        let lines = raw.filter { !$0.text.isEmpty }
        guard !lines.isEmpty else { status = .noText; return nil }
        guard lines.count <= 160 else { return nil }
        var compact = lines.map { $0.text.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression) }
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        // Vision can put the checkmark, heading and price in one observation, or split them.
        for i in compact.indices {
            compact[i] = compact[i].replacingOccurrences(of: #"^[✓✔√☑✅●·•◎○◉>›＜<【(]+|[!！】)]+$"#,
                                                         with: "", options: .regularExpression)
            if i > 0, compact[i] == "成功", ["支付", "交易", "付款"].contains(compact[i-1]) {
                compact[i] = compact[i-1] + compact[i]
            }
        }
        let content = compact.joined(separator: "\n")
        guard !matches(content, #"未支付|未付款|支付取消|取消支付|订单取消|未完成|立即支付|确认支付|确认付款|等待付款|待确认|退款成功|已退款|已退回|退款中|退款到账|支付失败|付款失败|交易失败|交易关闭|已关闭|待支付|待付款|支付中|收款成功|转账成功|已收款|已到账|收款到账|收入金额|已入账|入账成功|(?:^|\n)[+](?:¥|人民币)?\d|[$€£]|USD|HKD|JPY|港币|日元|美元|refund|failed"#)
        else { status = .excluded; return nil }
        let prefix = #"^[^\p{Han}\d¥+\-]{0,3}(?:微信支付|微信|支付宝|云闪付)?(?:当前状态|付款状态|交易状态|支付状态|订单状态)?[:：]?"#
        let success = #"(?:支付成功|付款成功|交易成功|已支付|已付款|扣款成功|消费成功|已成功付款|已成功支付|已完成支付|已完成付款|支付完成|付款完成|paymentsuccessful|paymentcomplete)"#
        let statusPattern = prefix + success + #"[!！:：·✓✔√]*(?:完成|查看详情|账单详情|返回商家)?(?=$|[-−¥0-9Y人民币])"#
        let markers = compact.indices.filter { i in
            let line = compact[i]
            if matches(line, statusPattern) { return true }
            guard i < 12, line.count <= 24, !matches(line, #"未|没|不|若|如果|如何|[?？]|失败|取消|吗|后|前|等待|待确认"#) else { return false }
            return matches(line, #"(?:支付成功|付款成功|交易成功|扣款成功|支付完成|付款完成)(?:$|[^\p{Han}]|返回|完成|查看|商家|实付|订单)"#)
        }
        let detail = matches(content, #"支付方式|付款方式|付款时间|支付时间|商户单号|交易单号|交易订单号|收款方|商户全称"#)
        let negative = #"^[-−–—﹣](?:¥)?[0-9]{1,6}(?:\.[0-9]{2})$"#
        let debit = compact.firstIndex(where: { matches($0, negative) })
        let debitDetail = detail && matches(content, #"账单详情|交易详情|交易单号|商户单号|交易订单号"#)
        let completion = compact.firstIndex(where: { matches($0, #"^(?:完成|返回商家|返回商户|查看账单|查看交易详情)$"#) })
        let provider = matches(content, #"微信支付|支付宝|微信付款|云闪付"#)
        let proof = compact.firstIndex(where: { matches($0, #"^(?:微信|支付宝)?(?:支付凭证|付款凭证|消费凭证)$"#) })
        let hasPrice = matches(content, #"(?:¥|人民币|CNY)\s*[0-9]|[0-9]\.[0-9]{2}元"#)
        let fallback = hasPrice && (detail || provider) ? (proof ?? completion) : nil
        guard let marker = markers.first ?? (debitDetail ? debit : nil) ?? fallback else {
            if matches(content, #"成功|已付|已支|支付|付款|交易"#) { status = .unclearStatus }
            else if hasPrice { status = .missingStatus }
            return nil
        }
        status = .noAmount

        // Accept only an entire amount line or a labelled payment amount. OCR may split ¥ and its number.
        let actual = #"^(?:实付金额|实付款|实际支付|实付|实扣金额|实际付款)[:：]?"#
        let label = #"^(?:支付金额|付款金额|交易金额|消费金额|金额)[:：]?"#
        let amount = #"^(?:-|−|–|—)?(?:¥|人民币|CNY)?([0-9]{1,6}|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.([0-9]{2}))?元?$"#
        var amounts: [(value: Int, actual: Bool, reliable: Bool, index: Int)] = []
        var reference: String?
        var merchant = ""
        let merchantLabel = #"^(?:收款方|商户全称|商户名称|收款商户|商家名称|商家|商户|收款单位)[:：]?"#
        func merchantCandidate(_ name: String) -> Bool {
            (2...40).contains(name.count) && matches(name, #"[A-Za-z\p{Han}]"#) &&
            !matches(name, #"当前状态|付款|商户|商品说明|商家|订单号|支付|金额|优惠|成功|完成|详情|时间|银行卡|余额|零钱|订单|交易|查看|银行|账单|服务|收款|单号|返回|方式|推荐|积分|红包|元$|通知|^[0-9]|[0-9]{6}|[¥@:：]|payment|CNY"#)
        }
        for (i, line) in compact.enumerated() {
            let previous = i > 0 ? compact[i - 1] : ""
            let next = i + 1 < compact.count ? compact[i + 1] : ""
            if matches(line, #"^(?:交易单号|交易订单号|订单号|商户单号|商户订单号|支付单号)[:：]?"#) {
                let tail = line.replacingOccurrences(of: #"^[^A-Za-z0-9]+"#, with: "", options: .regularExpression)
                let value = tail.isEmpty ? next : tail
                if reference == nil, matches(value, #"^[A-Za-z0-9_-]{10,80}$"#) { reference = digest(value) }
            }
            if matches(line, merchantLabel) {
                let tail = line.replacingOccurrences(of: merchantLabel, with: "", options: .regularExpression)
                let candidate = tail.isEmpty ? next : tail
                if merchantCandidate(candidate) { merchant = candidate }
            }
            if matches(previous, #"^(?:优惠|折扣|原价|红包|已优惠|订单金额|商品金额)[:：]?$"#) { continue }
            let explicit = matches(line, actual) || matches(previous, actual + "$")
            let labelled = explicit || matches(line, label) || matches(previous, label + "$")
            var stripped = line.replacingOccurrences(of: statusPattern, with: "", options: .regularExpression)
            if markers.contains(i), let price = stripped.range(of: #"(?:¥|人民币|CNY)\d+(?:\.\d{2})?元?$"#, options: .regularExpression) {
                stripped = String(stripped[price])
            }
            var number = stripped.replacingOccurrences(of: actual, with: "", options: .regularExpression)
            number = number.replacingOccurrences(of: label, with: "", options: .regularExpression)
            if matches(number, #"^[Y羊丫][0-9]{1,6}\.[0-9]{2}$"#), !markers.isEmpty {
                number = "¥" + number.dropFirst()
            }
            let currency = number.contains("¥") || number.contains("元") || number.contains("CNY") ||
                number.contains("人民币") || previous == "¥"
            let debitAmount = detail && matches(number, negative)
            guard currency || labelled || debitAmount || (number.contains(".") && abs(marker - i) <= 3),
                  matches(number, amount) else { continue }
            let digits = number.replacingOccurrences(of: #"[^0-9.]"#, with: "", options: .regularExpression)
            let parts = digits.split(separator: ".")
            guard let whole = parts.first.flatMap({ Int($0) }), whole < 1_000_000 else { continue }
            let value = whole * 100 + (parts.count == 2 ? Int(parts[1]) ?? 0 : 0)
            guard value > 0 else { continue }
            let reliable = lines[i].confidence >= 0.8 || (lines[i].confidence >= 0.3 && lines[i].verifiedDigits)
            let corroborated = lines[i].verifiedDigits && abs(marker - i) <= 3 &&
                matches(content, #"微信支付|支付宝|付款方式|支付方式|收款方|返回商家"#)
            amounts.append((value, explicit, reliable && (currency || labelled || debitAmount || corroborated), i))
        }
        let paid = amounts.filter(\.actual)
        let candidates = paid.isEmpty ? amounts : paid
        guard var best = candidates.first else { return nil }
        // A second opinion can only select an existing OCR candidate. An ambiguous
        // receipt remains pending, even if the model prefers one of the amounts.
        let corroborated = visualAnswer.flatMap(visualCents)
        if let alternative = candidates.first(where: { $0.value == corroborated }) {
            best = alternative
        }
        if merchant.isEmpty {
            for i in [best.index - 1, best.index + 1, marker + 1] where compact.indices.contains(i) {
                if merchantCandidate(compact[i]) { merchant = compact[i]; break }
            }
        }
        let weakHeader = lines[marker].confidence < 0.5 &&
            !(lines[marker].confidence >= 0.3 && lines[best.index].verifiedDigits && !markers.isEmpty)
        let confirmed = corroborated == best.value && markers.count == 1 &&
            lines[marker].confidence >= 0.8 && lines[best.index].confidence >= 0.6 &&
            (best.actual || compact[best.index].contains("¥")) && (detail || provider)
        let pending = (!best.reliable && !confirmed) || weakHeader ||
            Set(candidates.map(\.value)).count != 1 || markers.count > 1
        return Expense(id: UUID(), date: date, merchant: merchant, cents: best.value,
                       category: category(merchant), pending: pending, reference: reference)
    }
}
