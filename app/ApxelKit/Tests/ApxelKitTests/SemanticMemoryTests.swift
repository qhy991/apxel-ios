import Foundation
import Testing
@testable import ApxelKit

@MainActor
@Suite("On-device semantic retrieval")
struct SemanticMemoryTests {
    @Test func chineseAndWordPieces() {
        let tokenizer = MemoryTokenizer("你\n好\ncafe\n##s\n！\n")
        #expect(tokenizer.tokens("你好 CAFES！") == [101, 0, 1, 2, 3, 4, 102])
        #expect(tokenizer.tokens("cafex") == [101, 100, 102])
        let long = tokenizer.tokens(String(repeating: "你", count: 100))
        #expect(long.count == 64 && long.last == 102)
        #expect(SemanticMemory.language("Where’s my café?") == .english)
        #expect(SemanticMemory.language("AI 会议") == .simplifiedChinese)
    }

    @Test func energyPolicy() {
        #expect(SemanticMemory.canEncode(lowPower: false, thermal: .fair))
        #expect(!SemanticMemory.canEncode(lowPower: true, thermal: .nominal))
        #expect(!SemanticMemory.canEncode(lowPower: false, thermal: .serious))
        #expect(!SemanticMemory.canEncode(lowPower: false, thermal: .critical))
    }

    @Test func hybridKeepsKeywordsAndOlderSemanticMatch() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryStore(directory: dir)
        store.configure(enabled: true, automatic: false)
        for text in ["我不喜欢在人多的地方工作", "我喜欢咖啡", "我出门坐地铁", "我喜欢跑步", "我喜欢听歌"] {
            #expect(store.save(text))
        }
        let query = "适合办公的咖啡馆"
        let oldest = store.entries[4]
        #expect(!store.recall(query).contains(oldest))
        var matches = SemanticMemory.Result(encoder: "fixture")
        matches.scores[.init(id: oldest.id, slot: -1)] = 0.25
        matches.scores[.init(id: store.entries[2].id, slot: -1)] = 0.08
        matches.trim()
        #expect(store.recall(query, matches: matches).map(\.text) == ["我喜欢咖啡", oldest.text])
    }

    @Test func cacheLifecycleAndConcurrentClear() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryStore(directory: dir)
        let db = MemoryDatabase(directory: dir)
        store.configure(enabled: true, automatic: false)
        #expect(store.save("我喜欢喝茶"))
        let id = try #require(store.entries.first?.id)
        let key = MemoryDatabase.Key(id: id, slot: -1)
        let version = try db.load().version
        let vectors = [key: [Float(1), Float(0)]]
        try db.cache(vectors, encoder: "test", version: version)
        #expect(try db.vectors(encoder: "test", dimension: 2, version: version) == vectors)
        #expect(try db.vectors(encoder: "test", dimension: 3, version: version).isEmpty)
        #expect(try db.vectors(encoder: "another", dimension: 2, version: version).isEmpty)
        #expect(store.save("我喜欢喝咖啡", replacing: id))
        let edited = try db.load().version
        #expect(try db.vectors(encoder: "test", dimension: 2, version: edited).isEmpty)
        try db.cache(vectors, encoder: "test", version: edited)
        MemoryStore(directory: dir).clear()
        #expect(throws: (any Error).self) { try db.cache(vectors, encoder: "test", version: edited) }
        #expect(try db.vectors(encoder: "test", dimension: 2, version: db.load().version).isEmpty)
    }

    @Test func summaryDeletionAndOptOut() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryStore(directory: dir)
        let db = MemoryDatabase(directory: dir)
        store.configure(enabled: true, automatic: false, reflection: true)
        let session = UUID()
        let message = MemoryReflection(session: session, source: .chat, observation: .message("这个项目是做端侧推理的"))
        _ = try await store.reflect(message) { $0.contains("摘抄") ? "端侧推理" : "PROJECT" }
        #expect(store.summaries.count == 1)
        let key = MemoryDatabase.Key(id: session, slot: 0)
        try db.cache([key: [1]], encoder: "test", version: db.load().version)
        store.configure(enabled: true, automatic: false, reflection: false)
        let query = "继续上次的项目"
        #expect(await store.personalizedPrompt(query) == query)
        store.removeSummary(session)
        #expect(try db.vectors(encoder: "test", dimension: 1, version: db.load().version).isEmpty)
        #expect(store.save("我喜欢喝咖啡"))
        store.configure(enabled: false, automatic: false)
        #expect(await store.personalizedPrompt("咖啡") == "咖啡")
    }
}
