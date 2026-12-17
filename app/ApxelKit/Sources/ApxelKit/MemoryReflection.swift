import Foundation

public enum MemorySource: String, Codable, Sendable {
    case manual, chat, call, task
}

/// Only the application can supply an outcome. The model may retain or skip it,
/// never promote a preview to a successful write or queued mail to delivery.
public enum MemoryOutcome: String, Codable, Sendable {
    case event, reminder, alarm, queued, draft, agenda, openings, expenses, weather, handoff, inbox

    public func label(chinese: Bool) -> String {
        switch self {
        case .event: chinese ? "日程已保存" : "Calendar event saved"
        case .reminder: chinese ? "提醒已保存" : "Reminder saved"
        case .alarm: chinese ? "日程提醒已设置" : "Calendar alert set"
        case .queued: chinese ? "邮件已交给系统排队发送" : "Email queued in Mail"
        case .draft: chinese ? "邮件草稿已保存" : "Mail draft saved"
        case .agenda: chinese ? "查询了日程" : "Checked agenda"
        case .openings: chinese ? "查询了空闲时间" : "Checked availability"
        case .expenses: chinese ? "打开了消费查询" : "Opened spending query"
        case .weather: chinese ? "打开了天气卡片" : "Opened weather card"
        case .handoff: chinese ? "打开了系统操作卡片" : "Opened a handoff card"
        case .inbox: chinese ? "打开了收件箱" : "Opened inbox"
        }
    }
}

public struct MemorySummary: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var updated: Date
    public let source: MemorySource
    public internal(set) var lines: [Line]

    public enum Line: Codable, Equatable, Sendable {
        case fact(UUID)
        case project(String)
        case outcome(MemoryOutcome)
        case correction(UUID, String)
    }
}

/// Each decision is scoped to the current observation. Free-form model output
/// cannot write facts, choose arbitrary record IDs, or invoke assistant tools.
public struct MemoryReflection: Sendable {
    public enum Observation: Sendable {
        case message(String)
        case result(MemoryOutcome)
    }
    public enum Action: Equatable, Sendable {
        case create(String)
        case update(UUID, String)
        case reinforce(UUID)
        case summarize(MemorySummary.Line)
        case skip
    }

    public let session: UUID
    public let source: MemorySource
    public let observation: Observation

    public init(session: UUID, source: MemorySource, observation: Observation) {
        self.session = session
        self.source = source
        self.observation = observation
    }

    public typealias Infer = @MainActor (String) async throws -> String

    @MainActor
    public func decide(in store: MemoryStore, infer: Infer) async throws -> Action {
        guard store.reflecting else { return .skip }
        switch (source, observation) {
        case (.call, .message) where store.automatic: break
        case (.chat, .message), (.task, .result): break
        default: return .skip
        }
        func label(_ prompt: String) async throws -> String {
            try Task.checkCancellation()
            let answer = try await infer(prompt)
            try Task.checkCancellation()
            return answer.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }

        switch observation {
        case .result(let outcome):
            let result = try await label("""
            Classify the action as WRITE or READ. Preview or opening a card is READ. Only output one label.
            Action: \(outcome.label(chinese: false))
            Label:
            """)
            guard ["WRITE", "LABEL: WRITE"].contains(result) else { return .skip }
            return .summarize(.outcome(outcome))
        case .message(let raw):
            guard let text = Self.evidence(raw) else { return .skip }
            // A correction may use a present-time qualifier ("I now prefer…").
            // Remove it only for eligibility checks, never from the saved quote.
            let normalized = text.replacing(#/^我现在/#, with: "我")
            let personal = PersonalMemory.candidate(normalized) == nil ? nil : text
            if let personal {
                let candidates = store.recall(personal)
                if let exact = candidates.first(where: { Self.key($0.text) == Self.key(personal) }) {
                    return .reinforce(exact.id)
                }
                let kind = try await label(PersonalMemory.judge(personal))
                if ["DESIRE", "EVENT"].contains(kind) { return .skip }
                let durable = PersonalMemory.accepts(kind, for: normalized)
                if durable || kind == "OPINION" || kind == "REQUEST" {
                    for prior in candidates.filter({ Self.related($0.text, personal) }).prefix(2) {
                        let decision = try await label("""
                        Classify the relationship of the two user facts: CONTRADICTION, DUPLICATE, INDEPENDENT. Output one label only.
                        First: \(prior.text)
                        Second: \(personal)
                        Label:
                        """)
                        switch decision {
                        case "CONTRADICTION":
                            if prior.source == nil || prior.source == .manual || kind == "REQUEST" {
                                return .summarize(.correction(prior.id, personal))
                            }
                            return .update(prior.id, personal)
                        case "DUPLICATE": return .reinforce(prior.id)
                        case "INDEPENDENT": continue
                        default: return .skip
                        }
                    }
                }
                if durable { return .create(personal) }
            }
            let category = try await label("""
            Classify this user statement: PLAN, PROJECT, PROGRESS, TASK, QUESTION, CHITCHAT. Output one label only.
            Text: \(text)
            Label:
            """)
            guard ["PROJECT", "PROGRESS", "PLAN"].contains(category), text.count >= 8 else { return .skip }
            // Extractive summary. Accept only phrases present in the user's own words.
            let phrase = try await infer("""
            从以下原文中摘抄一个最能代表项目或进展的连续短语，最多32个字。只输出原文，不解释。
            \(text)
            """).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            try Task.checkCancellation()
            if (4...64).contains(phrase.count), text.contains(phrase) { return .summarize(.project(phrase)) }
            return text.count <= 48 ? .summarize(.project(text)) : .skip
        }
    }

    static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .punctuationCharacters).lowercased()
    }

    static func related(_ lhs: String, _ rhs: String) -> Bool {
        let overlap = PersonalMemory.terms(lhs).intersection(PersonalMemory.terms(rhs))
        let common: Set<String> = ["喜欢","我喜","我爱","我不","我想","以前","平时","习惯","现在","每天","我平",
                                   "i","like","love","prefer","to","a","the","my","is","am","in","and","usually"]
        return !overlap.subtracting(common).isEmpty
    }

    static func evidence(_ raw: String) -> String? {
        guard let text = PersonalMemory.clean(raw),
              text.firstMatch(of: #/(?i)[?？]|别记|忘记|不要记|隐私|保密|邮件|转发|提醒我|血压|诊断|病史|药物|账户|收入|工资|验证码|[a-z0-9_-]{24,}|don't remember|private|forget|email|salary|diagnosis|account/#) == nil else { return nil }
        return text
    }
}
