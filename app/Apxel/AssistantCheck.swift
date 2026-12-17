#if DEBUG
import ApxelKit
import SwiftUI

/// Debug-only, opt-in smoke test. It never instantiates EventKit, opens the mailbox or uses the microphone.
private actor FixtureCalendar: ScheduleStore {
    private(set) var reads = 0
    private(set) var writes = 0
    let events: [AgendaItem]

    init(day: Date) {
        events = [10, 11, 15].map { hour in
            let time = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
            return AgendaItem(id: "\(hour)", title: "Fixture \(hour)",
                              interval: DateInterval(start: time, duration: 3600))
        }
    }

    func events(in window: DateInterval) async throws -> [AgendaItem] {
        reads += 1
        return events.filter { $0.conflicts(with: window) }
    }
    func save(_ draft: ScheduleDraft, accepting conflicts: Set<AgendaItem>) async throws -> String? {
        writes += 1
        return nil
    }
    func addAlarm(to id: String, original: ScheduleDraft, minutes: Int) async throws { writes += 1 }
}

struct AssistantCheck: View {
    let name: String
    let finish: () -> Void
    @State private var report = ""

    var body: some View {
        VStack(spacing: 22) {
            ProgressView("Testing with sample data…")
            Button("Return to Assistant", action: finish).buttonStyle(.borderedProminent)
        }.task {
            await run()
            if !Task.isCancelled { finish() }
        }
    }

    private func run() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".assistant.txt")
        guard report.isEmpty, !FileManager.default.fileExists(atPath: file.path) else { return }
        func log(_ line: String) {
            report += line + "\n"
            try? report.write(to: file, atomically: true, encoding: .utf8)
        }
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        for _ in 0..<100 {
            guard !Task.isCancelled else { return }
            if UIApplication.shared.applicationState == .active { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let now = Date()
        let fixture = FixtureCalendar(day: Calendar.current.date(byAdding: .day, value: 1, to: now)!)
        let session = AssistantSession(store: fixture)
        let scheduler = AssistantScheduler(engine: makeEngine())
        defer { scheduler.release() }
        let store = ModelStore(root: ModelStore.defaultRoot())
        let installed = ModelManifest.all.filter(store.isPlaced)
        scheduler.configure(installed: installed, preferred: nil, store: store)
        log("installed " + installed.map(\.id).joined(separator: " "))
        if name.hasPrefix("semantic-") {
            for line in await MemoryStore.checkRetrieval() { log(line) }
            log("done")
            return
        }
        if name.hasPrefix("reflect-") {
            guard installed.contains(ModelManifest.lfm3Omni) else { log("missing Omni"); return }
            let model = ApxelModel(engine: scheduler.engine, store: store, entry: ModelManifest.lfm3Omni)
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let memory = MemoryStore(directory: directory)
            memory.configure(enabled: true, automatic: true, reflection: true)
            let queue = TaskReviews()
            for text in ["我喜欢喝咖啡", "我不喝咖啡了，以后更喜欢喝茶", "我想吃鱼了", "这个项目是做端侧推理的"] {
                queue.append(.message(text), to: memory)
            }
            for outcome in [MemoryOutcome.event, .draft, .queued, .weather] {
                queue.append(.result(outcome), to: memory, session: UUID())
            }
            await queue.process(memory, model: model)
            let persisted = MemoryStore(directory: directory)
            log("saved \(persisted.entries.map(\.text))")
            for summary in persisted.summaries {
                log("review \(summary.lines.compactMap { persisted.text(for: $0, chinese: true) })")
            }
            log("recall \(persisted.context("我喝什么？"))")
            log("reviews \(persisted.summaries.count) \(queue.status)")
            log("done")
            return
        }
        if name.hasPrefix("omnicall-") {
            guard installed.contains(ModelManifest.lfm3Omni) else { log("missing Omni"); return }
            let engine = scheduler.engine
            let omni = OmniSession()
            let media = OmniMedia()
            let folder = store.home(ModelManifest.lfm3Omni)
            let sample = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer {
                omni.releaseModel(on: engine)
                try? FileManager.default.removeItem(at: sample)
            }
            do {
                var audio = Data()
                for try await part in omni.voice(on: engine, folder: folder, text: "晴天的天空是什么颜色？") {
                    audio.append(part)
                }
                guard var detector = CallSpeech(rate: 24_000) else { throw EngineError.unavailable }
                let silence = Data(count: 24_000 * 4)
                let sequence = silence + audio + silence + audio + silence
                var captured = [Data]()
                var onsets = 0
                for offset in stride(from: 0, to: sequence.count, by: 4096) {
                    let block = sequence.subdata(in: offset..<min(sequence.count, offset + 4096))
                    for event in detector.append(block, playing: onsets == 1 && !captured.isEmpty) {
                        switch event {
                        case .began: onsets += 1
                        case .utterance(let pcm): captured.append(pcm)
                        }
                    }
                }
                log("handsfree starts=\(onsets) turns=\(captured.count)")
                guard let utterance = captured.first else { throw EngineError.unavailable }
                let transcript = try await omni.transcribeTurn(on: engine, folder: folder,
                    audio: try await media.resampleSpeech(utterance), language: .chinese)
                let answer = try await omni.replyToTurn(on: engine, folder: folder, text: transcript, history: [])
                audio.removeAll()
                for try await part in omni.voice(on: engine, folder: folder, text: String(answer.text.prefix(80))) {
                    audio.append(part)
                }
                log("speech \(transcript) \(answer.text) bytes=\(audio.count)")
                let preferences = MemoryStore(directory: sample)
                preferences.configure(enabled: true, automatic: true)
                for statement in ["我平时喜欢喝乌龙茶", "我想吃鱼了", "我习惯每天早上跑步", "我刚去跑步了", "我需要一杯拿铁", "我昨天买了一杯咖啡"] {
                    let accepted = try await omni.shouldRemember(statement, on: engine, folder: folder)
                    log("learn \(statement) \(accepted)")
                    if accepted { preferences.save(statement) }
                }
                let reopened = MemoryStore(directory: sample)
                let recall = try await omni.replyToTurn(on: engine, folder: folder,
                    text: reopened.prompt("我平时喜欢喝什么茶？"), history: [])
                log("recall \(reopened.entries.count) \(recall.text)")
                guard let image = UIImage(named: "ApxelMark")?.pngData() else { log("missing icon"); return }
                let picture = try await media.downsample(image, side: 256)
                let visual = try await omni.replyToTurn(on: engine, folder: folder,
                    text: "图中是什么字母？", history: [], photo: picture)
                log("frame \(visual.text)")
                log("done")
            } catch { log("unavailable \(Failure(error).message)") }
            return
        }
        if name.hasPrefix("alerts-") {
            let sample = """
            {"timezone":"UTC","current":{"time":"2030-12-30T07:00","temperature_2m":2,"weather_code":0},
            "daily":{"time":["2030-12-30","2030-12-31","2031-01-01","2031-01-02","2031-01-03","2031-01-04","2031-01-05"],
            "temperature_2m_max":[20,10,11,10,9,14,15],"temperature_2m_min":[1,2,3,4,5,6,7],
            "precipitation_probability_max":[null,90,60,10,50,0,30],"weather_code":[0,51,1,2,3,4,5]}}
            """
            do {
                let data = try JSONDecoder().decode(WeatherForecast.self, from: Data(sample.utf8))
                var items = Attention.cooling(data, now: .distantPast).map(Attention.Observation.forecast)
                items += ["请今天下班前确认项目预算", "今日促销，限时五折！"].map(Attention.Observation.unread)
                for (index, item) in items.enumerated() {
                    guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                    guard let output = try? await scheduler.generate(.attention(item), for: .attention) else {
                        log("observation \(index) skipped")
                        continue
                    }
                    log("observation \(index) \(output) \(Int((scheduler.lastSeconds ?? 0) * 1000))ms")
                }
                for input in ["导航到上海虹桥机场", "给小李打电话", "执行快捷指令回家模式"] {
                    guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                    let reply = try await scheduler.generate(.system(input), for: .planning)
                    log("handoff \(reply)")
                }
                log("done")
            } catch { log("unavailable") }
            return
        }
        if name.hasPrefix("botpsy-") {
            guard installed.contains(ModelManifest.botPsy) else { log("missing BotPsy"); return }
            for (expected, request) in [("agenda","明天有什么安排"), ("remind","明早八点提醒我带伞"),
                                        ("mail","帮我拟一封请假邮件"), ("total","上个月我一共花了多少钱")] {
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { log("interrupted"); return }
                await session.submit(request, now: now) { try await scheduler.generate($0, for: .planning) }
                var actual = session.tool?.rawValue ?? "none"
                if case .expenses(let query) = session.output { actual = query.modelSelected ? query.tool.rawValue : "fallback" }
                let ms = Int((scheduler.lastSeconds ?? 0) * 1000)
                log("\(expected) -> \(actual) model=\(scheduler.lastModel ?? "none") \(ms)ms")
            }
            scheduler.release()
            log("done reads=\(await fixture.reads) writes=\(await fixture.writes)")
            return
        }
        if name.hasPrefix("voice-") {
            let wav = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".fixture.wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            guard let voice = scheduler.selected(for: .transcription),
                  FileManager.default.fileExists(atPath: wav.path) else { log("missing fixture or model"); return }
            var hold = VoiceCommand()
            hold.begin()
            guard hold.release(recording: true, active: true) else { return }
            do {
                let transcript = try await AssistantMedia().readAudio(wav, engine: scheduler.engine, store: store, entry: voice)
                guard let command = hold.finish(transcript, active: !Task.isCancelled) else { return }
                log("recognized with \(voice.id)")
                await session.submit(command, now: now) { try await scheduler.generate($0, for: .planning) }
                log("tool=\(session.tool?.rawValue ?? "none") reminder=\(session.draft?.kind == .reminder) package=\(session.draft?.title.contains("快递") == true)")
                log("done reads=\(await fixture.reads) writes=\(await fixture.writes)")
            } catch { log("synthetic voice failed") }
            return
        }
        if name.hasPrefix("insights-") {
            let samples = [
                ("total", "我这个月喝了多少钱的咖啡？"), ("merchants", "过去三个月，我在哪家店花的钱最多？"),
                ("analysis", "帮我分析一下最近为什么开销这么大。"), ("recurring", "列出我所有可能的自动续费项目。"),
                ("weekdays", "这个月周末和工作日的消费有什么区别？"), ("unusual", "最近有哪些异常消费？")
            ]
            for (expected, request) in samples {
                guard UIApplication.shared.applicationState == .active, !Task.isCancelled else { log("interrupted"); return }
                await session.submit(request, now: now) { prompt in try await scheduler.generate(prompt, for: .planning) }
                if case .expenses(let query) = session.output {
                    let ms = Int((scheduler.lastSeconds ?? 0) * 1000)
                    log("\(expected) -> \(query.tool.rawValue) model=\(query.modelSelected) \(ms)ms")
                }
            }
            var book = ExpenseBook()
            for (shop, price) in [("示例咖啡", "12.00"), ("地铁", "5.00")] {
                book.ingest([ReceiptLine("付款成功"), ReceiptLine(shop), ReceiptLine("¥" + price)],
                            asset: UUID().uuidString, date: now)
            }
            let data = ExpenseInsights(book: book, report: ExpenseReport(book: book, date: now, now: now))
            if let reply = try? await scheduler.generate(data.focusPrompt, for: .planning) {
                log("total=\(data.total) focus=\(data.focus(reply)?.rawValue ?? "fallback")")
            }
            log("done reads=\(await fixture.reads) writes=\(await fixture.writes)")
            return
        }
        let nativeStart = ProcessInfo.processInfo.systemUptime
        await session.submit("明天每场会议前预留 30 分钟做准备", now: now)
        log("synthetic prep \(Int((ProcessInfo.processInfo.systemUptime - nativeStart) * 1000))ms")
        if case .preparations(_, _, let rows) = session.output {
            log("native count=\(rows.count) free=\(rows.filter(\.available).count)")
        } else { log("native failed") }
        let cases: [(String, String)] = [
            ("free", "周五上午忙不忙"),
            ("block", "我明天下午想抽半个钟头跟老陈对一下预算，看看什么时候能塞进去"),
            ("prep", "明天的会前都给我留二十分钟做准备，挤不下的告诉我"),
            ("remind", "明天十点别忘了取快递"),
            ("event", "明天三点约小刘谈合同"),
            ("agenda", "今天还有啥事儿"),
            ("block", "明天下午找时间写报告，越晚越好"),
            ("block", "明天下午帮我看看有没有一个小时，如果有就约张总聊项目进度，顺便给他写一封邀请邮件，提前十五分钟提醒我"),
            ("block", "明天下午找时间写报告，先给我选项")
        ]
        if let model = scheduler.selected(for: .planning) {
            log("planner " + model.id)
            for (expected, input) in cases {
                guard UIApplication.shared.applicationState == .active, !Task.isCancelled else { log("interrupted"); return }
                session.reset()
                var total = 0.0
                await session.submit(input, now: now, autoRead: true) { prompt in
                    let output = try await scheduler.generate(prompt, for: .planning)
                    total += scheduler.lastSeconds ?? 0
                    log("proposal " + String(output.prefix(160)))
                    return output
                }
                let nativeReminder = session.draft?.kind == .reminder ? "native-reminder" : "other"
                let observed = session.tool?.rawValue ?? (session.planFailed ? "invalid" : nativeReminder)
                let ms = Int(total * 1000)
                log("\(expected) -> \(observed) \(ms)ms")
                if expected == "block" {
                    log("choice \(session.booking?.choice.rawValue ?? "none")")
                    if let draft = session.draft {
                        log("alert \(draft.alert ?? 0) invite \(draft.invitation)")
                        log("slot \(draft.start.formatted(date: .omitted, time: .shortened)) \(draft.minutes)min \(draft.title)")
                    }
                }
            }
        } else { log("no eligible planner") }
        scheduler.release()
        guard !Task.isCancelled else { return }
        let media = AssistantMedia()
        let sample = "2026-12-18 14:30-16:00 项目评审"
        let image = UIGraphicsImageRenderer(size: CGSize(width: 780, height: 100)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 780, height: 100))
            (sample as NSString).draw(at: CGPoint(x: 32, y: 24), withAttributes: [
                .font: UIFont.systemFont(ofSize: 40), .foregroundColor: UIColor.black
            ])
        }
        if let data = image.pngData(), let text = try? await media.readImage(data) {
            let parsed = AssistantPlanner().plan(text, now: now)
            if case .review(let draft) = parsed { log("OCR \(draft.minutes)min \(draft.title)") }
            else { log("OCR not parsed \(text)") }
        } else { log("OCR unavailable") }
        guard !Task.isCancelled else { return }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".fixture.wav")
        if let voice = scheduler.selected(for: .transcription),
           FileManager.default.fileExists(atPath: wav.path), UIApplication.shared.applicationState == .active {
            do {
                let text = try await media.readAudio(wav, engine: scheduler.engine, store: store, entry: voice)
                log("speech \(voice.id) \(text.prefix(120))")
                session.reset()
                await session.submit(text, now: now, autoRead: true) { prompt in
                    try await scheduler.generate(prompt, for: .planning)
                }
                log("speech tool \(session.tool?.rawValue ?? "none")")
                if let draft = session.draft {
                    log("speech draft \(draft.kind) \(draft.start.formatted(date: .omitted, time: .shortened)) \(draft.title)")
                }
            } catch { log("speech failed \(error.localizedDescription)") }
        }
        log("done reads=\(await fixture.reads) writes=\(await fixture.writes)")
    }
}
#endif
