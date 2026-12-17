import Foundation
import Testing
@testable import ApxelKit

@Suite("Agent reflection and SQLite migration")
@MainActor
struct MemoryReviewTests {
    private func workspace(_ body: (URL) async throws -> Void) async rethrows {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try await body(path)
    }

    @Test func migrateOnceAndKeepConsent() async throws {
        try await workspace { dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let legacy = dir.appending(path: "preferences.json")
            let input = """
            {"enabled":true,"automatic":true,"entries":[{"id":"12345678-1234-5678-1234-567812345678",
            "mentions":7,"updated":12345678,"text":"我喜欢喝乌龙茶"}]}
            """
            try Data(input.utf8).write(to: legacy)
            let store = MemoryStore(directory: dir)
            #expect(store.enabled && store.automatic && !store.reflecting)
            #expect(store.entries.first?.mentions == 7)
            #expect(store.entries.first?.updated == Date(timeIntervalSinceReferenceDate: 12345678))
            #expect(!FileManager.default.fileExists(atPath: legacy.path))
            let bytes = try Data(contentsOf: dir.appending(path: "memories.sqlite"))
            #expect(bytes.starts(with: "SQLite format 3".utf8))
            store.clear()
            try Data(input.utf8).write(to: legacy)
            #expect(MemoryStore(directory: dir).entries.isEmpty)
        }
    }

    @Test func correctionAndSummaryAcrossSessions() async throws {
        try await workspace { dir in
            let store = MemoryStore(directory: dir)
            store.configure(enabled: true, automatic: true, reflection: true)
            let session = UUID()
            func review(_ text: String) -> MemoryReflection {
                MemoryReflection(session: session, source: .chat, observation: .message(text))
            }
            let before = "我喜欢喝咖啡"
            let after = "我不喝咖啡了，以后更喜欢喝茶"
            _ = try await store.reflect(review(before)) { _ in "PREFERENCE" }
            let id = try #require(store.entries.first?.id)
            let correction = try await store.reflect(review(after)) { $0.contains("relationship") ? "CONTRADICTION" : "OPINION" }
            #expect(correction == .update(id, after))
            _ = try await store.reflect(review("这个项目是做端侧推理的")) { $0.contains("摘抄") ? "端侧推理" : "PROJECT" }
            let reopened = MemoryStore(directory: dir)
            #expect(reopened.entries.map(\.text) == [after])
            #expect(reopened.summaries.count == 1)
            #expect(reopened.summaries.first?.lines == [.fact(id), .project("端侧推理")])
            _ = try await reopened.reflect(.init(session: UUID(), source: .task, observation: .result(.queued))) { _ in "WRITE" }
            #expect(reopened.prompt("继续上次的项目").contains("端侧推理"))
            #expect(reopened.prompt("上次邮件怎么样？").contains("排队发送"))
            reopened.remove(id)
            #expect(reopened.summaries.last?.lines == [.project("端侧推理")])
            reopened.clear()
            #expect(MemoryStore(directory: dir).summaries.isEmpty)
        }
    }

    @Test func protectExplicitMemory() async throws {
        try await workspace { dir in
            let store = MemoryStore(directory: dir)
            store.configure(enabled: true, automatic: false, reflection: true)
            #expect(store.save("我叫小林"))
            let id = try #require(store.entries.first?.id)
            let new = "我叫小陈"
            let item = MemoryReflection(session: UUID(), source: .chat, observation: .message(new))
            let action = try await store.reflect(item) { $0.contains("relationship") ? "CONTRADICTION" : "NAME" }
            #expect(action == .summarize(.correction(id,new)))
            #expect(!store.prompt("我叫什么？").contains(new))
            let summary = try #require(store.summaries.first)
            store.keepOriginal(in: summary.id, line: .correction(id, new))
            #expect(store.summaries.isEmpty && store.entries.first?.text == "我叫小林")
            #expect(store.save(new, replacing: id))
            #expect(store.summaries.isEmpty && store.entries.first?.text == new)
        }
    }

    @Test func outcomeIsBoundToReceipt() async throws {
        try await workspace { dir in
            let store = MemoryStore(directory: dir)
            store.configure(enabled: true, automatic: false, reflection: true)
            let call = MemoryReflection(session: UUID(), source: .call, observation: .message("我喜欢绿茶"))
            _ = try await store.reflect(call) { _ in Issue.record("Call learning not enabled"); return "" }
            let item = MemoryReflection(session: UUID(), source: .task, observation: .result(.queued))
            _ = try await store.reflect(item) { _ in "sent to me" }
            #expect(store.summaries.isEmpty)
            _ = try await store.reflect(item) { _ in "WRITE" }
            #expect(store.summaries.first?.lines == [.outcome(.queued)])
            #expect(store.entries.isEmpty)
            store.configure(enabled: true, automatic: false, reflection: false)
            #expect(store.context("上次的邮件").isEmpty)
        }
    }

    @Test func revocationAndPrivacy() async throws {
        try await workspace { dir in
            let store = MemoryStore(directory: dir)
            let item = MemoryReflection(session: UUID(), source: .chat, observation: .message("我偏好红茶"))
            _ = try await store.reflect(item) { _ in Issue.record("no consent"); return "" }
            store.configure(enabled: true, automatic: false, reflection: true)
            for text in ["我的邮箱是a@example.org", "我的验证码是123456", "请忘记这段话", "我叫小张\n第二条", "我在处理工资"] {
                let unsafe = MemoryReflection(session: UUID(), source: .chat, observation: .message(text))
                _ = try await store.reflect(unsafe) { _ in Issue.record("private input"); return "" }
            }
            _ = try await store.reflect(item) { _ in
                store.clear()
                return "PREFERENCE"
            }
            #expect(store.entries.isEmpty && store.summaries.isEmpty)
            _ = try await store.reflect(item) { _ in
                store.configure(enabled: false, automatic: false)
                return "PREFERENCE"
            }
            #expect(store.entries.isEmpty && !store.enabled)
        }
    }

    @Test func staleWriterCannotUndelete() async {
        await workspace { dir in
            let first = MemoryStore(directory: dir)
            first.configure(enabled: true, automatic: true)
            #expect(first.save("I like tea"))
            let second = MemoryStore(directory: dir)
            first.clear()
            #expect(!second.save("I like coffee"))
            #expect(MemoryStore(directory: dir).entries.isEmpty)
        }
    }
}
