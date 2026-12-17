import Foundation
import Testing
@testable import ApxelKit

private actor CalendarStub: ScheduleStore {
    var listed: [AgendaItem] = []
    var reads = 0
    var writes = 0
    var alarms = 0
    var denied = false

    func deny() { denied = true }
    func setEvents(_ events: [AgendaItem]) { listed = events }
    func events(in window: DateInterval) async throws -> [AgendaItem] {
        reads += 1
        if denied { throw ScheduleError.calendarAccess }
        return listed
    }

    func save(_ draft: ScheduleDraft, accepting conflicts: Set<AgendaItem>) async throws -> String? {
        if !listed.isEmpty && (draft.requiresFreeTime || Set(listed) != conflicts) {
            throw ScheduleError.conflicts(listed)
        }
        try await Task.sleep(for: .milliseconds(15))
        writes += 1
        return "event-id"
    }

    func addAlarm(to id: String, original: ScheduleDraft, minutes: Int) async throws {
        #expect(id == "event-id")
        #expect(minutes == 15)
        alarms += 1
    }
}

@Suite("Personal assistant")
struct AssistantTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()
    func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }
    var now: Date { date(16, 10) }
    var planner: AssistantPlanner { AssistantPlanner(calendar: calendar) }
    func item(_ id: String, _ start: Int, _ end: Int, busy: Bool = true) -> AgendaItem {
        AgendaItem(id: id, title: id, interval: DateInterval(start: date(17, start), end: date(17, end)), busy: busy)
    }

    @Test func abbreviatedMorningsUseTheRequestedCalendarDay() throws {
        let command = "明早八点提醒我带伞。"
        let call = try #require(AssistantToolCall.decode(#"{"tool":"remind","title":"带伞"}"#, request: command))
        let late = date(31, 23, 55)
        guard case .review(let draft) = planner.plan(command, now: late, toolCall: call) else {
            Issue.record("Expected a reminder draft")
            return
        }
        #expect(draft.kind == .reminder && draft.title == "带伞" && !draft.needsTime)
        #expect(draft.start == calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 8)))
        #expect(planner.plan("今早有什么安排？", now: now) ==
                .agenda(DateInterval(start: date(16, 8), end: date(16, 12))))
        #expect(planner.plan("明早有空吗？", now: now) ==
                .availability(DateInterval(start: date(17, 8), end: date(17, 12)), minutes: 60))
        #expect(planner.plan("明早或后天八点提醒我带伞", now: now) == .clarify)
    }

    @Test @MainActor func weatherUsesAgentOrQuickModeWithoutCalendarAccess() async {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        let text = "北京明天会下雨吗？"
        await session.submit(text, autoRead: true) { _ in #"{"tool":"weather"}"# }
        #expect(session.tool == .weather && session.output == .weather(WeatherQuery(text)))
        await session.submit("天气预报")
        #expect(session.output == .weather(WeatherQuery("天气预报")) && session.tool == nil)
        await session.submit(text) { _ in "invalid" }
        #expect(session.output == .weather(WeatherQuery(text)) && session.tool == nil)
        #expect(await store.reads == 0)
        #expect(await store.writes == 0)
    }

    @Test func agendaAndAvailability() {
        let today = DateInterval(start: date(16, 0), end: date(17, 0))
        for question in ["今天有什么会？", "我今天有哪些安排？", "Today's agenda"] {
            #expect(planner.plan(question, now: now) == .agenda(today))
        }
        let afternoon = DateInterval(start: date(17, 13), end: date(17, 18))
        for question in ["明天下午有没有连续一个小时的空闲时间？", "Find free time tomorrow afternoon"] {
            #expect(planner.plan(question, now: now) == .availability(afternoon, minutes: 60))
        }
        #expect(planner.plan("明天下午三点半有空吗", now: now) ==
                .availability(DateInterval(start: date(17, 15, 30), duration: 3600), minutes: 60))
    }

    @Test func datesAndDrafts() throws {
        for (text, title, time, length) in [
            ("下周三下午三点安排一个半小时的产品讨论会", "产品讨论会", date(23, 15), 90),
            ("帮我明天14:30安排产品评审，30分钟", "产品评审", date(17, 14, 30), 30),
            ("Schedule Review tomorrow at 3pm for 30 minutes", "Review", date(17, 15), 30),
            ("明天下午两点提醒我给供应商打电话", "给供应商打电话", date(17, 14), 60)
        ] {
            guard case .review(let d) = planner.plan(text, now: now) else { Issue.record("\(text)"); continue }
            #expect(d.title == title, "\(text) -> \(d.title)")
            #expect(d.start == time)
            #expect(d.minutes == length)
            #expect(d.kind == (text.contains("提醒") ? .reminder : .event))
        }
        for text in ["明天25:90安排开会", "明天三点或者四点开会", "明天后天开会", "明天25点安排会议", "明天安排0分钟会议"] {
            #expect(planner.plan(text, now: now) == .clarify, "\(text) -> \(planner.plan(text, now: now))")
        }
        #expect(planner.plan("给我写封邮件", now: now) == .mail("给我写封邮件"))
        #expect(planner.plan("写一首诗", now: now) == .conversation)
    }

    @Test func screenshotAndCorrections() {
        guard case .review(let d) = planner.plan("产品评审\n2026年12月18日 14:30–16:00", now: now) else {
            Issue.record("Expected a screenshot draft"); return
        }
        #expect(d.start == date(18, 14, 30))
        #expect(d.minutes == 90)
        #expect(d.title == "产品评审")
        guard case .review(let hyphen) = planner.plan("2026-12-18 14:30-16:00 评审", now: now) else {
            Issue.record("Missing ISO date range"); return
        }
        #expect(hyphen.start == d.start && hyphen.end == d.end)
        #expect(planner.plan("明天下午三点有会吗", now: now) == .agenda(DateInterval(start: date(17, 15), duration: 3600)))
        guard case .review(let edited) = planner.plan("改到下午五点", now: now, draft: d) else {
            Issue.record("Missing follow-up"); return
        }
        #expect(edited.id == d.id && edited.start == date(18, 17) && edited.minutes == 90)
        #expect(planner.plan("2月30日 11:00开会", now: now) == .clarify)
        #expect(planner.plan("明天 15:00–14:00 讨论", now: now) == .clarify)
    }

    @Test func mailIntentBoundaries() {
        for text in ["帮我查看收件箱", "总结未读邮件", "Read my emails"] {
            #expect(planner.plan(text, now: now) == .inbox)
        }
        let request = "明天十点提醒我发邮件"
        guard case .review(let task) = planner.plan(request, now: now) else {
            Issue.record("Missing reminder"); return
        }
        #expect(task.kind == .reminder && task.title == "发邮件")
    }

    @Test func daylightSaving() {
        var c = calendar
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let day = c.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        guard case .agenda(let window) = AssistantPlanner(calendar: c).plan("今天的日程", now: day) else {
            Issue.record("Expected today's agenda"); return
        }
        #expect(window.duration == 23 * 3600)
        #expect(AssistantPlanner(calendar: c).plan("今天02:30安排开会", now: day) == .clarify)
    }

    @Test func gaps() {
        let window = DateInterval(start: date(17, 9), end: date(17, 18))
        let list = [item("late", 16, 22), item("overlap", 10, 12), item("early", 8, 11),
                    item("touch", 12, 13), item("free", 14, 15, busy: false)]
        #expect(AgendaItem.openings(in: window, events: list, minutes: 180) ==
                [DateInterval(start: date(17, 13), end: date(17, 16))])
        #expect(AgendaItem.openings(in: window, events: list, minutes: 181).isEmpty)
        #expect(!item("outside", 18, 19).conflicts(with: window))
        #expect(AgendaItem.openings(in: window, events: [item("all", 0, 23)], minutes: 1).isEmpty)
    }

    @Test @MainActor func followUpAndSingleCommit() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("明天下午有空吗", now: now, calendar: calendar)
        await session.submit("那就帮我安排一个小时的项目讨论", now: now, calendar: calendar)
        let initial = try #require(session.draft)
        #expect(initial.start == date(17, 13))
        #expect(initial.title == "项目讨论")
        await session.submit("往后推半小时", now: now, calendar: calendar)
        let changed = try #require(session.draft)
        #expect(changed.start == date(17, 13, 30))
        await session.confirm(initial)
        #expect(await store.writes == 0)
        async let first: Void = session.confirm(changed)
        async let second: Void = session.confirm(changed)
        _ = await (first,second)
        await session.submit("提前十五分钟提醒我", now: now, calendar: calendar)
        #expect(session.output == .alarm(15))
        await session.confirmAlarm(15)
        #expect(await store.alarms == 1)
        #expect(await store.writes == 1)
        #expect(session.receipts.count == 1)
        session.clearHistory()
        #expect(session.receipts.isEmpty)
    }

    @Test @MainActor func noFalseAvailability() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await store.deny()
        await session.submit("明天下午找空档", now: now, calendar: calendar)
        #expect(session.problem as? ScheduleError == .calendarAccess)
        #expect(session.output == .home)
        await session.submit("明天下午三点有空就安排产品讨论", now: now, calendar: calendar)
        let draft = try #require(session.draft)
        #expect(draft.requiresFreeTime)
        await store.setEvents([item("busy", 15, 16)])
        await session.confirm(draft)
        await session.confirm(draft, acceptConflicts: true)
        #expect(await store.writes == 0)
        #expect(session.draft == draft)
    }

    @Test @MainActor func newConflictsRequireAnotherReview() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        let draft = ScheduleDraft(kind: .event, title: "Demo", start: date(17, 13))
        session.review(draft)
        await store.setEvents([item("first", 13, 15)])
        await session.confirm(draft)
        await store.setEvents([item("second", 13, 14)])
        await session.confirm(draft, acceptConflicts: true)
        #expect(await store.writes == 0)
        await session.confirm(draft, acceptConflicts: true)
        #expect(await store.writes == 1)
    }
}

extension AssistantTests {
    @Test func onlyCompleteAllowlistedCalls() {
        for response in [
            #"{"tool":"delete"}"#, #"{"tool":"send"}"#, #"{"tool":"free","tool":"agenda"}"#,
            #"{"tool":"agenda","url":"example.org"}"#, #"{"tool":"event","title":"编造"}"#,
            #"{"tool":"block"}"#, #"{"tool":"mail"}{"tool":"free"}"#, #"OK {"tool":"chat"}"#
        ] {
            #expect(AssistantToolCall.decode(response, request: "明天开会") == nil)
        }
    }

    @Test @MainActor func agentFindsGapAndPreparesDraft() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await store.setEvents([item("unavailable", 13, 14)])
        let request = "明天下午想花半个钟头跟老陈聊预算，能塞进去吗"
        await session.submit(request, now: now, calendar: calendar, autoRead: true) { prompt in
            #expect(prompt.prompt.contains(request))
            #expect(!prompt.prompt.contains("unavailable"))
            if prompt.prompt.contains("[14:00,17:30]") { return #"{"tool":"early"}"# }
            return #"{"tool":"block","title":"跟老陈聊预算"}"#
        }
        let draft = try #require(session.draft)
        #expect(session.tool == .block)
        #expect(draft.title == "跟老陈聊预算")
        #expect(draft.start == date(17, 14))
        #expect(draft.minutes == 30)
        #expect(draft.requiresFreeTime)
        #expect(await store.reads == 1)
        #expect(await store.writes == 0)
        await store.setEvents([item("late change", 14, 15)])
        await session.confirm(draft, acceptConflicts: true)
        #expect(await store.writes == 0)
    }

    @Test @MainActor func plannerChoosesWithoutKeywordGate() async {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("明天我能喘口气吗", now: now, calendar: calendar) { _ in
            #"{"tool":"free"}"#
        }
        guard case .proposed(let action) = session.output else { Issue.record("Missing preview"); return }
        #expect(await store.reads == 0)
        await session.acceptProposal(action, now: now)
        await session.acceptProposal(action, now: now)
        #expect(await store.reads == 1)
        await session.submit("今天有什么会", now: now, calendar: calendar, autoRead: true) { _ in
            #"{"tool":"chat"}"#
        }
        #expect(session.output == .conversation("今天有什么会"))
        #expect(await store.reads == 1)
        await session.submit("忙不忙", now: now, calendar: calendar, autoRead: true) { _ in
            #"{"tool":"free"}"#
        }
        #expect(await store.reads == 1)
    }

    @Test @MainActor func badPlanAndReminderCannotReadCalendar() async {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("今天的日程", now: now, calendar: calendar, autoRead: true) { _ in "not JSON" }
        #expect(session.planFailed)
        await session.submit("明天十点别忘了取快递", now: now, calendar: calendar, autoRead: true) { _ in
            #"{"tool":"agenda"}"#
        }
        #expect(session.draft?.kind == .reminder)
        #expect(session.tool == nil)
        await session.submit("今天查一下收件箱", now: now, calendar: calendar, autoRead: true) { _ in
            #"{"tool":"agenda"}"#
        }
        #expect(session.output == .inbox)
        #expect(await store.reads == 0)
        #expect(await store.writes == 0)
    }

    @Test @MainActor func prepIncludesPreviousDayAndSkipsReservedSlots() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        let late = AgendaItem(id: "late", title: "late", interval: DateInterval(start: date(16, 23), end: date(16, 23, 50)))
        let reserved = AgendaItem(id: "prep", title: "会前准备 · noon",
                                  interval: DateInterval(start: date(17, 11, 30), end: date(17, 12)), preparation: true)
        await store.setEvents([late, item("midnight", 0, 1), reserved, item("noon", 12, 13),
                               item("transparent", 14, 15, busy: false), item("review", 15, 16)])
        await session.submit("明天会前留半小时", now: now, calendar: calendar, autoRead: true) { _ in
            #"{"tool":"prep"}"#
        }
        guard case .preparations(_, 30, let list) = session.output else { Issue.record("Missing suggestions"); return }
        #expect(list.map(\.available) == [false, false, true])
        #expect(list.map(\.reserved) == [false, true, false])
        session.prepare(try #require(list.last), title: "会前准备 · review")
        #expect(session.draft?.start == date(17, 14, 30))
        #expect(session.draft?.preparationFor == "review")
        #expect(await store.writes == 0)
    }

    @Test @MainActor func multilinePreviewAndCancellation() async {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("明天\n有哪些会", now: now, calendar: calendar, autoRead: true) { prompt in
            #expect(prompt.prompt.contains("明天 有哪些会"))
            return #"{"tool":"agenda"}"#
        }
        guard case .proposed = session.output else { Issue.record("Missing preview"); return }
        let pending = Task {
            await session.submit("明天的安排", now: now, calendar: calendar, autoRead: true) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return #"{"tool":"agenda"}"#
            }
        }
        await pending.value
        #expect(!session.running)
        #expect(session.output == .home)
        #expect(await store.reads == 0)
    }

    @Test func localModelSelection() {
        let small = ModelManifest.qwen3_06B
        let medium = ModelManifest.miniCPM5_2B
        let large = ModelManifest.miniCPM5_15B
        let installed = [large, small, medium]
        #expect(AssistantRouting.select(.planning, installed: installed, preferred: large.id, warm: nil, constrained: false) == medium)
        #expect(AssistantRouting.select(.planning, installed: installed, preferred: nil, warm: small.id, constrained: false) == small)
        #expect(AssistantRouting.select(.planning, installed: [large], preferred: nil, warm: large.id, constrained: true) == nil)
        #expect(AssistantRouting.select(.mail, installed: installed, preferred: large.id, warm: small.id, constrained: false) == large)
    }
}

extension AssistantTests {
    @Test @MainActor func compoundSchedulingAndPrivacy() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        let request = "明天下午帮我看看有没有一个小时，如果有就约张总聊项目进度，顺便给他写一封邀请邮件，提前十五分钟提醒我"
        await store.setEvents([item("private", 14, 16)])
        await session.submit(request, now: now, calendar: calendar) { prompt in
            #expect(!prompt.prompt.contains("给他写一封邀请邮件"))
            return #"{"tool":"block","title":"帮我看看有没有一个小时，如果有就约张总聊项目进度"}"#
        }
        guard case .proposed(let action) = session.output else { Issue.record("missing proposal"); return }
        #expect(await store.reads == 0)
        await session.acceptProposal(action, now: now) { prompt in
            #expect(prompt.prompt.contains("[13:00,17:00]"))
            #expect(!prompt.prompt.contains("private"))
            return #"{"tool":"late"}"#
        }
        let options = try #require(session.booking)
        #expect(options.starts == [date(17, 13), date(17, 16), date(17, 17)])
        let draft = try #require(session.draft)
        #expect(draft.title == "约张总聊项目进度")
        #expect(draft.start == date(17, 17))
        #expect(draft.alert == 15)
        #expect(draft.invitation)
        session.chooseStart(date(17, 14), from: options)
        #expect(session.draft == draft)
        session.chooseStart(date(17, 13), from: options)
        #expect(session.draft?.start == date(17, 13))
        await session.confirm(draft)
        #expect(await store.writes == 0)
        await store.setEvents([])
        let changed = try #require(session.draft)
        await session.confirm(changed)
        #expect(session.savedInvitation)
        #expect(await store.writes == 1)
    }

    @Test @MainActor func invalidStepCanOnlyOfferRealOptions() async throws {
        for reply in [#"{"tool":"list"}"#, #"{"tool":"save"}"#, #"{"tool":"early","time":"22:00"}"#] {
            let session = AssistantSession(store: CalendarStub())
            await session.submit("明天下午找时间写报告", now: now, calendar: calendar, autoRead: true) { prompt in
                prompt.prompt.contains("查到可用时间") ? reply : #"{"tool":"block","title":"写报告"}"#
            }
            #expect(session.draft == nil)
            let options = try #require(session.booking)
            session.chooseStart(date(17, 17), from: options)
            #expect(session.draft?.title == "写报告")
            #expect(session.draft?.requiresFreeTime == true)
        }
    }

    @Test @MainActor func zeroOrOneOptionSkipsSecondCall() async {
        for end in [17, 18] {
            let store = CalendarStub()
            await store.setEvents([item("busy", 13, end)])
            let session = AssistantSession(store: store)
            await session.submit("明天下午找时间写报告", now: now, calendar: calendar, autoRead: true) { prompt in
                #expect(!prompt.prompt.contains("查到可用时间"))
                return #"{"tool":"block","title":"写报告"}"#
            }
            #expect(session.draft?.start == (end == 17 ? date(17, 17) : nil))
            #expect(await store.writes == 0)
        }
    }
}

extension AssistantTests {
    @MainActor @Test func expensesUseReadOnlyTools() async {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("本月消费", now: now, calendar: calendar, autoRead: true) { prompt in
            #expect(prompt.prompt.hasSuffix("本月消费 =>"))
            return #"{"tool":"merchants"}"#
        }
        guard case .expenses(let query) = session.output else { Issue.record("Missing ledger query"); return }
        #expect(query.tool == .merchants && query.modelSelected)
        for invalid in [#"{"tool":"mail"}"#, #"{"tool":"total","amount":999}"#, "unusual", #"{"tool":"unusual","tool":"total"}"#] {
            await session.submit("本月消费", autoRead: true) { _ in invalid }
            guard case .expenses(let local) = session.output else { Issue.record("Missing fallback"); return }
            #expect(local.tool == .total && !local.modelSelected)
        }
        #expect(await store.reads == 0)
        #expect(await store.writes == 0)
        #expect(session.draft == nil)
    }
}

extension AssistantTests {
    @MainActor @Test func prepareAddressedEmail() async {
        let calendar = CalendarStub()
        let session = AssistantSession(store: calendar)
        let request = " 给demo@163.com发一封邮件告诉它我想吃鱼了"
        for reply in [nil, #"{"tool":"mail"}"#, #"{"tool":"agenda"}"#, "broken"] as [String?] {
            if let reply {
                await session.submit(request, autoRead: true) { _ in reply }
            } else {
                await session.submit(request)
            }
            guard case .mail(let draft) = session.output else { Issue.record("Expected a draft"); return }
            #expect(draft.recipient == "demo@163.com")
            #expect(draft.subject == "我想吃鱼了")
            #expect(draft.body == "我想吃鱼了")
            #expect(draft.instructions == draft.body)
        }
        #expect(await calendar.reads == 0)
        #expect(await calendar.writes == 0)
    }

    @Test func mailEnvelopeBoundaries() {
        let labeled = MailDraft(request: "发邮件给 Test+work@example.org，主题：聚餐，正文：今晚想吃鱼。你呢？")
        #expect(labeled.recipient == "Test+work@example.org")
        #expect(labeled.subject == "聚餐")
        #expect(labeled.body == "今晚想吃鱼。你呢？")
        let second = MailDraft(request: "帮我给 demo@sub.example.org 写封邮件，告诉她最近很忙。周五再聊。")
        #expect(second.subject == "最近很忙")
        #expect(second.body == "最近很忙。周五再聊。")
        let reversed = MailDraft(request: "发邮件给demo@example.org，告诉他们我想吃鱼了")
        #expect(reversed.recipient == "demo@example.org" && reversed.body == "我想吃鱼了")
        let en = MailDraft(request: "Email Sam@example.org saying Hello there.")
        #expect(en.recipient == "Sam@example.org")
        #expect(en.body == "Hello there.")
        #expect(MailDraft(request: "给demo@example.org发一封邮件").body.isEmpty)
        for unsafe in ["给张三发邮件，正文：请联系 info@example.org", "给a@example.org和b@example.com发邮件",
                       "明天提醒我给demo@ex.org发邮件", "查看来自 a@example.org 的邮件",
                       "给bad..address@example.org发邮件", "发邮件给 a@example.org\nBcc: hidden@example.org",
                       "Email a@bad.tld?bcc=other", "发邮件给x@example.org.other-0"] {
            #expect(MailDraft(request: unsafe).recipient.isEmpty)
        }
    }
}

extension AssistantTests {
    @MainActor @Test func systemActionsOnlyPropose() async throws {
        let store = CalendarStub()
        let session = AssistantSession(store: store)
        await session.submit("导航到机场，用公共交通", autoRead: true) { q in
            let schema = try q.schema()
            #expect(schema.contains("transit"))
            return #"{"tool":"transit"}"#
        }
        guard case .system(let request) = session.output else { Issue.record("Missing handoff"); return }
        #expect(request.modelSelected && request.action == .transit && request.target == "机场")
        await session.submit("给小李打电话") { _ in #"{"tool":"shortcut"}"# }
        guard case .system(let contact) = session.output else { Issue.record("Missing picker"); return }
        #expect(!contact.modelSelected && contact.action == .contact)
        #expect(await store.reads == 0)
        #expect(await store.writes == 0)
    }
}
