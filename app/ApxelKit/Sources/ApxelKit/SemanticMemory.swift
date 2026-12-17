import Accelerate
import Foundation
import NaturalLanguage

actor SemanticMemory {
    typealias Key = MemoryDatabase.Key
    struct Result: Sendable {
        var scores: [Key: Float] = [:]
        var encoder = "lexical"
        var indexed = 0

        // If there is a strong match, discard the weak tail even when it clears
        // the absolute threshold. Lexical matches remain eligible independently.
        mutating func trim() {
            guard let best = scores.values.max() else { return }
            scores = scores.filter { $0.value >= best - 0.12 }
        }
    }

    private var bge: MemoryEncoder?
    private var triedBGE = false
    private var apple = [NLLanguage: NLEmbedding]()

    static func language(_ text: String) -> NLLanguage {
        text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) } ? .simplifiedChinese : .english
    }

    private static func normalized(_ v: [Float]?) -> [Float]? {
        guard let v, !v.isEmpty else { return nil }
        let length = sqrt(vDSP.dot(v, v))
        guard length.isFinite, length > 0 else { return nil }
        return vDSP.divide(v, length)
    }

    static func canEncode(lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Bool {
        !lowPower && thermal != .serious && thermal != .critical
    }

    private var canEncode: Bool {
        let process = ProcessInfo.processInfo
        return Self.canEncode(lowPower: process.isLowPowerModeEnabled, thermal: process.thermalState)
    }

    func prepareChinese() {
        guard !triedBGE, !Task.isCancelled, canEncode else { return }
        triedBGE = true
        if FileManager.default.fileExists(atPath: MemoryEncoder.directory.path) {
            bge = try? MemoryEncoder(directory: MemoryEncoder.directory)
        }
    }

    func release() {
        apple.removeAll()
        bge = nil
        triedBGE = false
    }

    func search(_ text: String, book: MemoryBook, database: MemoryDatabase, useBGE: Bool) throws -> Result {
        try Task.checkCancellation()
        guard book.enabled, canEncode else { return Result() }
        let query = String(text.prefix(400))
        let language = Self.language(query)
        var documents = book.entries.map { (Key(id: $0.id, slot: -1), $0.text) }
        if book.reflection {
            for summary in book.summaries {
                for (slot, line) in summary.lines.enumerated() {
                    if case .project(let details) = line {
                        documents.append((Key(id: summary.id, slot: slot), details))
                    }
                }
            }
        }
        documents.removeAll { Self.language($0.1) != language }
        guard !documents.isEmpty else { return Result() }

        let encode: (String) -> [Float]?
        let name: String
        let baseline: Float
        if language == .simplifiedChinese && useBGE { prepareChinese() }
        try Task.checkCancellation()
        if language == .simplifiedChinese, useBGE, let bge {
            name = "bge-small-zh-v1.5-64-v1"
            encode = { try? bge.encode($0) }
            baseline = 0.34
        } else {
            if apple[language] == nil { apple[language] = NLEmbedding.sentenceEmbedding(for: language) }
            guard let model = apple[language] else { return Result() }
            name = "apple-\(language.rawValue)-\(model.revision)-\(model.dimension)"
            encode = { model.vector(for: $0)?.map(Float.init) }
            // Apple's Chinese vectors have a much higher background cosine than English.
            baseline = language == .simplifiedChinese ? 0.94 : 0.25
        }
        guard let q = Self.normalized(encode(query)) else {
            if useBGE && language == .simplifiedChinese && bge != nil {
                return try search(text, book: book, database: database, useBGE: false)
            }
            return Result()
        }
        let cached = try database.vectors(encoder: name, dimension: q.count, version: book.version)
        var added = [Key: [Float]]()
        var result = Result(encoder: name)
        for (key, content) in documents {
            try Task.checkCancellation()
            // Bound first-use work after a migration. Later queries fill any remaining gaps.
            if cached[key] == nil && added.count < 12 {
                added[key] = Self.normalized(encode(content))
            }
            guard let v = cached[key] ?? added[key], v.count == q.count else { continue }
            let similarity = vDSP.dot(q, v)
            if similarity > baseline {
                result.scores[key] = min(1, (similarity - baseline) / (1 - baseline))
            }
        }
        try Task.checkCancellation()
        try database.cache(added, encoder: name, version: book.version)
        result.trim()
        result.indexed = added.count
        return result
    }
}

#if DEBUG
extension MemoryStore {
    /// Synthetic preferences only. No access to the application's memory database.
    public static func checkRetrieval() async -> [String] {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MemoryStore(directory: directory)
        store.configure(enabled: true, automatic: false)
        let facts = ["我不太喜欢在人多的地方工作。", "我出门通常坐地铁", "我不吃肉",
                     "我喜欢喝黑咖啡。", "我每天早晨会跑步。", "我喜欢短一点的回复", "我在做一个端侧推理项目",
                     "I dislike working in crowded places.", "I like black coffee.", "I run every morning."]
        for fact in facts { store.save(fact) }
        var lines = [String]()
        func indices(_ items: [String]) -> [Int] { items.map { facts.firstIndex(of: $0) ?? -1 } }
        let queries = ["附近有没有适合我办公的咖啡馆？", "去机场怎么走", "晚饭点什么菜比较好", "Find me a cafe where I can work."]
        _ = await store.retrieve(queries[0], useBGE: false)
        let load = Date()
        await store.prepareRetrieval()
        lines.append("prepare ms=\(Date().timeIntervalSince(load) * 1000)")
        for (i, query) in queries.enumerated() {
            lines.append("q\(i) lexical \(indices(store.context(query)))")
            for useBGE in i == 3 ? [false] : [false, true] {
                let start = Date()
                let result = await store.retrieve(query, useBGE: useBGE)
                let ms = Date().timeIntervalSince(start) * 1000
                lines.append("q\(i) \(result.encoder) \(indices(result.facts)) new=\(result.indexed) ms=\(ms.formatted())")
            }
        }
        var timings = [Double]()
        for i in 0..<21 {
            let start = Date()
            let result = await store.retrieve(queries[i % 3])
            if result.indexed == 0 { timings.append(Date().timeIntervalSince(start) * 1000) }
        }
        if timings.count == 21 {
            timings.sort()
            lines.append("warm n=21 p50=\(timings[10]) p95=\(timings[19])")
        }
        await store.releaseRetrieval()
        let reopened = MemoryStore(directory: directory)
        let warm = await reopened.retrieve(queries[0])
        lines.append("reopen new=\(warm.indexed) \(indices(warm.facts))")
        if let item = reopened.entries.first(where: { $0.text == facts[0] }) { reopened.remove(item.id) }
        let after = await reopened.retrieve(queries[0])
        lines.append("deleted=\(!after.facts.contains(facts[0]))")
        if #available(iOS 17.4, macOS 14.4, *),
           let devices = try? await WhisperEncoderBenchmark.plan(MemoryEncoder.directory.appending(path: MemoryEncoder.file),
                                                                 units: .cpuAndNeuralEngine) {
            lines.append("plan \(devices)")
        }
        return lines
    }
}
#endif
