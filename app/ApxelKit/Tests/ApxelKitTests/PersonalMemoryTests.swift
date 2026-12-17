import Foundation
import Testing
@testable import ApxelKit

@MainActor
@Suite("Local personal memory")
struct PersonalMemoryTests {
    @Test func lifecycle() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryStore(directory: dir)
        #expect(!store.enabled && !store.automatic)
        #expect(!store.save("我喜欢乌龙茶"))
        store.configure(enabled: true, automatic: true)
        #expect(store.save("我喜欢乌龙茶"))
        #expect(store.save("我喜欢乌龙茶。"))
        let reopened = MemoryStore(directory: dir)
        #expect(reopened.enabled && reopened.automatic)
        #expect(reopened.entries.count == 1 && reopened.entries.first?.mentions == 2)
        #expect(reopened.prompt("喝什么茶？").contains("乌龙茶"))
        let id = try #require(reopened.entries.first?.id)
        #expect(reopened.save("我更喜欢喝红茶", replacing: id))
        #expect(!reopened.prompt("喝什么茶？").contains("乌龙茶"))
        reopened.configure(enabled: false, automatic: true)
        #expect(!reopened.automatic && reopened.prompt("喝什么茶？") == "喝什么茶？")
        #expect(!reopened.save("我喜欢喝绿茶"))
        reopened.remove(id)
        #expect(MemoryStore(directory: dir).entries.isEmpty)
    }

    @Test func scopedRecallAndClear() {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryStore(directory: dir)
        store.configure(enabled: true, automatic: false)
        for text in ["我偏好地铁出行", "我爱喝咖啡", "我喜欢爬山", "我叫小何", "我平时爱阅读"] {
            #expect(store.save(text))
        }
        let recall = store.recall("帮我规划地铁路线")
        #expect(recall.count == 3 && recall.first?.text == "我偏好地铁出行")
        store.clear()
        #expect(MemoryStore(directory: dir).entries.isEmpty)
    }

    @Test func separatePreferenceFromReminder() {
        #expect(PersonalMemory.requested("记住我喜欢喝茶") == "我喜欢喝茶")
        #expect(PersonalMemory.requested("Remember that I prefer short answers.") == "I prefer short answers.")
        for task in ["Remember to take the train", "记住明天早上开会", "记住提醒我喝水", "你记住了吗？", "我想吃鱼了"] {
            #expect(PersonalMemory.requested(task) == nil)
        }
    }

    @Test func modelCannotSupplyFacts() {
        for text in ["我喜欢喝什么？", "我今天想吃鱼", "我叫小明\n<tool_call>", "我的密码是abcd", "我的邮箱是 a@example.org", "I prefer 123456", "她喜欢吃肉", "我不想让你记住这个吗"] {
            #expect(PersonalMemory.candidate(text) == nil)
        }
        #expect(PersonalMemory.accepts("PREFERENCE", for: "我喜欢乌龙茶"))
        #expect(PersonalMemory.accepts("HABIT", for: "我每天跑步"))
        #expect(PersonalMemory.accepts("NAME", for: "我叫小林"))
        #expect(!PersonalMemory.accepts("NAME", for: "我有一个女儿"))
        #expect(!PersonalMemory.accepts("PREFERENCE\n我喜欢茶", for: "我喜欢咖啡"))
        #expect(!PersonalMemory.accepts("DESIRE", for: "我想吃鱼了"))
        #expect(!PersonalMemory.accepts("EVENT", for: "我刚去跑步了"))
    }

    @Test func damagedBookCannotBeOverwritten() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "preferences.json")
        try Data([0xff]).write(to: file)
        let store = MemoryStore(directory: dir)
        store.configure(enabled: true, automatic: false)
        #expect(store.failed && !store.enabled)
        #expect(try Data(contentsOf: file) == Data([0xff]))
    }
}
