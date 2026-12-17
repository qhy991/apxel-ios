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
        #expect(Set(names) == Set(AssistantToolCall.Tool.allCases.filter { $0 != .weather }.map(\.rawValue)))
        #expect(!names.contains("send") && !names.contains("save"))
        let answer = try #require(command.decode(call("remind", title: "带伞")))
        let proposal = try #require(AssistantToolCall.decode(answer, request: command.input))
        #expect(proposal.tool == .reminder && proposal.title == "带伞")
        let expense = PlannerRequest.expense("这月的支出总额")
        #expect(expense.decode(call("agenda")) == nil)
        #expect(expense.decode(call("total")).flatMap(ExpenseQuery.decode) == .total)
    }

    @Test func speechOnlyReordersScheduleTools() throws {
        let command = PlannerRequest.schedule("明天下午三点提醒我去开会。")
        func definitions(_ spoken: Bool) throws -> [NSDictionary] {
            let data = Data(try command.schema(spoken: spoken).utf8)
            return try #require(JSONSerialization.jsonObject(with: data) as? [NSDictionary])
        }
        let typed = try definitions(false)
        let voice = try definitions(true)
        #expect(voice.count == typed.count && Set(voice) == Set(typed))
        let names = voice.compactMap { ($0["function"] as? NSDictionary)?["name"] as? String }
        #expect(names.prefix(3) == ["remind", "block", "event"])
        #expect(try PlannerRequest.schedule("另一条语音").schema(spoken: true) == command.schema(spoken: true))
        let booking = PlannerRequest.booking("最早", early: .distantPast, late: .distantFuture, calendar: .current)
        for request in [booking, .expense("总支出")] {
            #expect(try request.schema(spoken: true) == request.schema())
        }
    }

    @Test func definitionsContainNoRequests() throws {
        let a = PlannerRequest.schedule("private calendar title")
        let b = PlannerRequest.schedule("another private title")
        let schema = try a.schema()
        #expect(try b.schema() == schema)
        #expect(!schema.contains("private"))
        #expect(try PlannerRequest.expense("private purchase").schema() != schema)
        #expect(try !PlannerRequest.expense("private purchase").schema().contains("private"))
        let booking = PlannerRequest.booking("private slot", early: .distantPast, late: .distantFuture, calendar: .current)
        #expect(try !booking.schema().contains("private"))
        #expect(try booking.schema() != schema)
    }

    @Test func directSelectionHasNoReasoningAndTitlesGetRoom() {
        let booking = PlannerRequest.booking("晚一点", early: .distantPast, late: .distantFuture, calendar: .current)
        for request in [booking, .expense("本月花了多少")] {
            for native in [true, false] {
                #expect(request.budget(native: native) == .init(thinking: false, tokens: 64))
            }
        }
        for (bytes, native, json) in [(64, 384, 128), (65, 512, 256), (192, 512, 256), (193, 768, 512)] {
            let request = PlannerRequest.schedule(String(repeating: "a", count: bytes))
            #expect(request.budget(native: true) == .init(thinking: true, tokens: native))
            #expect(request.budget(native: false) == .init(thinking: false, tokens: json))
        }
        #expect(PlannerRequest.schedule(String(repeating: "会", count: 22)).budget(native: true).tokens == 512)
    }

    @Test func nativeAndJSONProposalsShareArgumentValidation() throws {
        let schedule = PlannerRequest.schedule("提醒我读\"新书\"")
        let reordered = #"{"title":"读\"新书\"","tool":"remind"}"#
        let validated = try #require(schedule.validatedJSON(reordered))
        #expect(schedule.decode(call("remind", title: "读\"新书\"")) == validated)
        for output in [#"{"tool":"agenda","title":"读"}"#, #"{"tool":"event","title":"明天"}"#,
                       #"{"title":"读","title":"读","tool":"event"}"#, #"{"tool":"total"}"#,
                       #"{"tool":"mail","send":true}"#, #"{"tool":"agenda"}{"tool":"chat"}"#,
                       #"{"tool":"remind","title":"读""#] {
            #expect(schedule.validatedJSON(output) == nil)
        }
        #expect(PlannerRequest.expense("消费").validatedJSON(#"{"tool":"agenda"}"#) == nil)
        #expect(PlannerRequest.expense("消费").decode(call("total", title: "消费")) == nil)
    }

    @Test func JSONMailEchoIsRemovedAndCannotBecomeADraftArgument() {
        let mail = PlannerRequest.schedule("写封邮件说明明天请假")
        #expect(mail.validatedJSON(#"{"tool":"mail","title":"写封邮件说明明天请假"}"#) == #"{"tool":"mail"}"#)
        #expect(mail.validatedJSON(#"{"tool":"mail","title":"明天请假"}"#) == nil)
        #expect(mail.decode(call("mail", title: mail.input)) == nil)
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

    @Test func voiceReuseRequiresTheSelectedEmptyPlannerAndRoomForWhisper() {
        func keep(open: ModelEntry? = ModelManifest.botPsy, selected: ModelEntry? = ModelManifest.botPsy,
                  speech: ModelEntry = ModelManifest.whisperLargeV3Turbo, history: Bool = false,
                  constrained: Bool = false, bytes: Int = 2560 << 20) -> Bool {
            AssistantRouting.canRetainPlanner(open: open, selected: selected, speech: speech,
                hasHistory: history, constrained: constrained, availableBytes: bytes)
        }
        #expect(keep())
        #expect(!keep(open: nil))
        #expect(!keep(selected: nil))
        #expect(!keep(selected: ModelManifest.qwen3_06B))
        #expect(!keep(open: ModelManifest.miniCPM5_2B, selected: ModelManifest.miniCPM5_2B))
        #expect(!keep(speech: ModelManifest.lfm3Omni))
        #expect(!keep(history: true))
        #expect(!keep(constrained: true))
        #expect(!keep(bytes: (2560 << 20) - 1))
        #expect(!keep(bytes: 0))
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
