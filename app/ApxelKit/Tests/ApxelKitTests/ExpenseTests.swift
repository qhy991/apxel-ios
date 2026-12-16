import Foundation
import Testing
@testable import ApxelKit

@Suite("Automatic expenses")
struct ExpenseTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func lines(_ values: String...) -> [ReceiptLine] { values.map { ReceiptLine($0) } }

    @Test func amountsAreExact() {
        let cases = [("￥1,238.50", 123850), ("¥ 0.01", 1), ("实付金额：23.80元", 2380), ("¥18", 1800)]
        for (text, expected) in cases {
            let result = ReceiptReader.read(lines("支付成功", "星巴克咖啡", text, "完成"), date: now)
            #expect(result?.cents == expected)
            #expect(result?.category == .dining)
            #expect(result?.pending == false)
        }
        let result = ReceiptReader.read(lines("付款成功", "¥38.00", "优惠", "¥8.00", "实付", "¥30.00",
                                              "收款方", "地铁出行"), date: now)
        #expect(result?.cents == 3000)
        #expect(result?.category == .travel)
        #expect(result?.pending == false)
    }

    @Test func noIncomeFailedPaymentsOrUnrelatedImages() {
        for state in ["退款成功", "付款失败", "交易失败", "收款成功", "待付款", "转账成功", "已到账", "微信聊天"] {
            #expect(ReceiptReader.read(lines(state, "超市", "¥29.80"), date: now) == nil)
        }
        for amount in ["¥1.234", "¥12.3", "¥00.00", "$20.00", "+¥20.00", "订单号123456789", "支付失败"] {
            #expect(ReceiptReader.read(lines("支付成功", amount), date: now) == nil)
        }
        #expect(ReceiptReader.read(lines("交易成功", "¥100.00", "已退款"), date: now) == nil)
    }

    @Test func explicitExclusionsStopBeforeExtraOCR() {
        for state in ["退款成功", "支付失败", "付款失败", "收款成功", "交易关闭", "待付款", "已 退 款"] {
            for heading in ["", "支付成功"] {
                let rows = lines(heading, "¥29.80", state)
                #expect(ReceiptReader.followUp(rows, date: now) == .finish)
                var book = ExpenseBook()
                #expect(book.ingest(rows, asset: "sample", date: now, visualAnswer: "29.80") == .excluded)
                #expect(book.entries.isEmpty)
            }
        }
    }

    @Test func recoveryAndNumericChecksAreStillAvailable() {
        #expect(ReceiptReader.followUp([], date: now) == .recoverText)
        #expect(ReceiptReader.followUp(lines("¥29.80", "完成"), date: now) == .recoverText)
        #expect(ReceiptReader.followUp(lines("付款成功"), date: now) == .recoverText)
        #expect(ReceiptReader.followUp(lines("支付成功", "29.80"), date: now) == .verifyDigits)
        #expect(ReceiptReader.followUp(lines("支付成功", "¥29.80"), date: now) == .finish)
    }

    @Test func ambiguousAmountsAndConfidence() {
        let uncertain = [ReceiptLine("付款成功"), ReceiptLine("¥28.50", confidence: 0.4)]
        #expect(ReceiptReader.read(uncertain, date: now)?.pending == true)
        #expect(ReceiptReader.read(lines("支付成功", "¥28.00", "¥27.00"), date: now)?.pending == true)
        #expect(ReceiptReader.read(lines("支付成功", "22.00"), date: now)?.pending == true)
    }

    @Test func persistentDedupAndCorrection() throws {
        var book = ExpenseBook()
        let a = lines("支付成功", "地铁出行", "¥5.90", "交易单号", "1234567890123456", "敏感截图文字")
        book.ingest(a, asset: "privateasset", date: now)
        book.ingest(a, asset: "privateasset", date: now)
        book.ingest(a, asset: "second", date: now.addingTimeInterval(300))
        #expect(book.entries.count == 1)
        let data = try JSONEncoder().encode(book)
        let serialized = String(decoding: data, as: UTF8.self)
        for secret in ["privateasset", "1234567890123456", "敏感截图文字"] { #expect(!serialized.contains(secret)) }
        book = try JSONDecoder().decode(ExpenseBook.self, from: data)
        book.ingest(lines("支付成功", "地铁出行", "¥5.90"), asset: "other", date: now.addingTimeInterval(60))
        let window = DateInterval(start: now, duration: 100)
        #expect(book.entries.count == 2)
        #expect(book.total(in: window) == 590)
        var pending = try #require(book.entries.last)
        #expect(pending.pending)
        pending.cents = 1200
        pending.pending = false
        book.update(pending)
        #expect(book.total(in: window) == 1790)
        #expect(book.total(in: DateInterval(start: now, duration: 60)) == 590)
        book.remove(pending.id)
        #expect(book.hasProcessed("other"))
        #expect(book.total(in: window) == 590)
    }
}

extension ExpenseTests {
    @Test func independentDigitCheck() {
        #expect(ReceiptReader.sameAmount("¥28.50", "·28.50"))
        #expect(!ReceiptReader.sameAmount("¥28.50", "·28.60"))
        #expect(!ReceiptReader.sameAmount("¥28.50", "128.50"))
        let receipt = [ReceiptLine("支付成功", confidence: 0.5),
                       ReceiptLine("¥28.50", confidence: 0.5, verifiedDigits: true)]
        #expect(ReceiptReader.read(receipt, date: now)?.pending == false)
    }
}

extension ExpenseTests {
    @Test func successHeadersAndRewards() {
        for rows in [
            lines("V支付成功", "瑞幸咖啡", "¥12.80", "积分+1", "完成"),
            lines("✓ 支付成功", "瑞幸咖啡", "¥12.80", "积分+1", "完成"),
            lines("支付宝", "支付成功 ¥12.80", "便利店", "积分+2", "完成"),
            lines("微信支付", "支付", "成功", "瑞幸咖啡", "Y12.80", "完成"),
            lines("账单详情", "瑞幸咖啡", "-12.80", "当前状态：支付成功", "付款方式", "零钱"),
            lines("交易详情", "瑞幸咖啡", "−12.80", "付款方式", "零钱", "交易单号")
        ] {
            let result = ReceiptReader.read(rows, date: now)
            #expect(result?.cents == 1280)
            #expect(result?.pending == false)
        }
        for rows in [lines("交易成功", "+¥28.00", "付款方式", "银行卡"),
                     lines("账单详情", "-28.00", "已退款", "付款方式"),
                     lines("钱包", "优惠 -28.00", "交易单号"),
                     lines("支付成功了吗", "¥12.00", "聊天")] {
            #expect(ReceiptReader.read(rows, date: now) == nil)
        }
    }

    @Test func retrySkippedLegacyAssetOnce() throws {
        var original = ExpenseBook()
        let recent = Date().addingTimeInterval(-60)
        original.ingest(lines("支付成功", "¥2.50"), asset: "shot", date: recent)
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        old["entries"] = []
        old["skipped"] = nil
        old["lastScreenshot"] = nil
        old["lastStatus"] = nil
        var book = try JSONDecoder().decode(ExpenseBook.self, from: JSONSerialization.data(withJSONObject: old))
        book.prepareForScan()
        #expect(book.hasProcessed("shot", at: Date().addingTimeInterval(-3600)))
        #expect(!book.hasProcessed("shot", at: recent))
        let received = lines("✓支付成功", "¥2.50", "积分+1")
        #expect(book.ingest(received, asset: "shot", date: recent) == .logged)
        #expect(book.ingest(received, asset: "shot", date: recent) == .duplicate)
        #expect(book.entries.count == 1)
        book.remove(try #require(book.entries.first).id)
        book = try JSONDecoder().decode(ExpenseBook.self, from: JSONEncoder().encode(book))
        book.prepareForScan()
        #expect(book.hasProcessed("shot", at: recent))
        #expect(book.ingest(lines("付款成功"), asset: "blank", date: recent) == .noAmount)
        #expect(book.hasProcessed("blank", at: recent))
        #expect(book.lastStatus == .noAmount)
    }
}

extension ExpenseTests {
    @Test func paymentHeadersAndUnpaidOrders() {
        for rows in [lines("微信支付", "¥19.00", "示例商户", "完成"),
                     lines("支付宝", "商家付款成功", "¥19.00", "返回商家"),
                     lines("微信支付凭证", "收款方", "示例商户", "¥19.00")] {
            let result = ReceiptReader.read(rows, date: now)
            #expect(result?.cents == 1900)
            #expect(result?.pending == false)
        }
        for label in ["未支付成功", "请确认付款", "如果支付成功", "支付成功后领取奖励", "未完成", "支付失败", "等待付款"] {
            let rows = lines("支付宝", label, "¥19.00")
            #expect(ReceiptReader.read(rows, date: now) == nil)
        }
        #expect(ReceiptReader.read(lines("微信支付", "¥19.00", "确认支付", "完成"), date: now) == nil)
    }
}
