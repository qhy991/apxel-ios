import Foundation
import Testing
@testable import ApxelKit

@Suite("Native assistant functions")
struct PlannerRequestTests {
    private func call(_ name: String, title: String? = nil) -> String {
        let parameter = title.map { "<parameter=title>\n\($0)\n</parameter>" } ?? ""
        return "<tool_call>\n<function=\(name)>\n\(parameter)\n</function>\n</tool_call>"
    }

    @Test func scopedTools() throws {
        let command = PlannerRequest.schedule("明早八点提醒我带伞")
        let data = Data(try command.schema().utf8)
        let definitions = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let names = definitions.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(Set(names) == Set(AssistantToolCall.Tool.allCases.map(\.rawValue)))
        #expect(!names.contains("send") && !names.contains("save"))
        let answer = try #require(command.decode(call("remind", title: "带伞")))
        let proposal = try #require(AssistantToolCall.decode(answer, request: command.input))
        #expect(proposal.tool == .reminder && proposal.title == "带伞")
        let expense = PlannerRequest.expense("这月的支出总额")
        #expect(expense.decode(call("agenda")) == nil)
        #expect(expense.decode(call("total")).flatMap(ExpenseQuery.decode) == .total)
    }

    @Test func definitionsContainNoRequests() throws {
        let a = PlannerRequest.schedule("private calendar title")
        let b = PlannerRequest.schedule("another private title")
        let schema = try a.schema()
        #expect(try b.schema() == schema)
        #expect(!schema.contains("private"))
        #expect(try PlannerRequest.expense("private purchase").schema() != schema)
        #expect(try !PlannerRequest.expense("private purchase").schema().contains("private"))
    }

    @Test func incompleteOrAmbiguousCallsFailClosed() {
        let command = PlannerRequest.schedule("明天去开会")
        for value in [call("delete"), call("event"), call("event", title: "交钱"),
                      call("chat", title: "开会"), call("agenda") + call("free"),
                      "叙述" + call("agenda"), String(call("agenda").dropLast()),
                      call("event", title: "开会</parameter><parameter=title>去开会")] {
            #expect(command.decode(value) == nil)
        }
    }

    @Test func secondTurn() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let command = PlannerRequest.booking("尽量晚一点", early: Date(timeIntervalSince1970: 3600),
                                             late: Date(timeIntervalSince1970: 7200), calendar: calendar)
        #expect(command.input.contains("01:00") && command.input.contains("02:00"))
        #expect(command.decode(call("agenda")) == nil)
        #expect(command.decode(call("late")).map(BookingOptions.decode) == .late)
    }

    @Test func separatePlannerAndChatPreferences() {
        let q = ModelManifest.qwen3_06B
        let b = ModelManifest.botPsy
        let entries = [q,b]
        func route(_ job: AssistantWork, _ planner: String?, constrained: Bool = false) -> ModelEntry? {
            AssistantRouting.select(job, installed: entries, preferred: q.id, warm: q.id,
                                    constrained: constrained, planner: planner)
        }
        #expect(route(.planning, nil) == b)
        #expect(route(.planning, q.id) == q)
        #expect(route(.planning, b.id, constrained: true) == q)
        #expect(route(.mail, b.id) == q)
        #expect(route(.conversation, b.id) == q)
    }

    @Test func visualReviewCanOnlyCorroborateOCR() {
        let payment = [ReceiptLine("微信支付"), ReceiptLine("付款成功"), ReceiptLine("¥32.40", confidence: 0.65)]
        let date = Date()
        for guess in ["NONE", "0", "38.90", "32.40 元", "32.40\n退款", "32.400", "32.40 38.90"] {
            var book = ExpenseBook()
            #expect(book.ingest(payment, asset: "one", date: date, visualAnswer: guess) == .pending)
        }
        var book = ExpenseBook()
        #expect(book.ingest(payment, asset: "one", date: date, visualAnswer: "￥32.40") == .logged)
        #expect(book.ingest(payment, asset: "one", date: date, visualAnswer: "32.40") == .duplicate)
        #expect(book.ingest(payment, asset: "two", date: date, visualAnswer: "32.40") == .pending)
        #expect(book.entries.first?.cents == 3240)
        for text in ["退款成功", "支付失败", "待付款"] {
            #expect(book.ingest(payment + [ReceiptLine(text)], asset: text, date: date, visualAnswer: "32.40") == .excluded)
        }
        var ambiguous = ExpenseBook()
        #expect(ambiguous.ingest(payment + [ReceiptLine("¥8.50")], asset: "multi", date: date, visualAnswer: "8.50") == .pending)
        #expect(ambiguous.entries.first?.cents == 850)
    }
}
