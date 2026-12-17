import CoreML
import Foundation

/// WordPiece for the pinned Chinese BERT vocabulary. Reserve [CLS] and [SEP].
struct MemoryTokenizer {
    let vocabulary: [String: Int]

    init(_ text: String) {
        var ids: [String: Int] = [:]
        for (id, word) in text.components(separatedBy: "\n").enumerated() where !word.isEmpty {
            ids[word] = id
        }
        vocabulary = ids
    }

    func tokens(_ text: String) -> [Int] {
        var ids = [101]
        var word = ""
        func flush() {
            guard !word.isEmpty else { return }
            defer { word = "" }
            let start = ids.count
            var rest = word[...]
            while !rest.isEmpty && ids.count < 63 {
                let prefix = ids.count == start ? "" : "##"
                var end = rest.endIndex
                while end > rest.startIndex && vocabulary[prefix + rest[..<end]] == nil {
                    end = rest.index(before: end)
                }
                guard end > rest.startIndex else {
                    ids.removeSubrange(start...)
                    ids.append(100)
                    return
                }
                ids.append(vocabulary[prefix + rest[..<end]]!)
                rest = rest[end...]
            }
        }
        for c in text.lowercased() {
            if ids.count == 63 { break }
            if c.isASCII && (c.isLetter || c.isNumber) { word.append(c) }
            else {
                flush()
                if !c.isWhitespace && ids.count < 63 { ids.append(vocabulary[String(c)] ?? 100) }
            }
        }
        flush()
        return ids + [102]
    }
}

/// Kept inside the retrieval actor. Only lookup, masking and CLS extraction use native buffers.
final class MemoryEncoder {
    static var directory: URL { Bundle.main.bundleURL.appending(path: "MemoryEncoder") }
    static let file = "MemoryEncoder.mlmodelc"
    private let tokenizer: MemoryTokenizer
    private let table: Data
    private let model: MLModel

    init(directory: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: directory.appending(path: Self.file), configuration: config)
        tokenizer = MemoryTokenizer(try String(contentsOf: directory.appending(path: "vocab.txt"), encoding: .utf8))
        table = try Data(contentsOf: directory.appending(path: "words.bin"), options: .mappedIfSafe)
        guard table.count == 21128 * 512 * 2, tokenizer.vocabulary.values.allSatisfy({ $0 < 21128 }),
              tokenizer.vocabulary["[CLS]"] == 101, tokenizer.vocabulary["[SEP]"] == 102 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func encode(_ text: String) throws -> [Float] {
        let ids = tokenizer.tokens(text)
        let tokens = try MLMultiArray(shape: [1,512,1,64], dataType: .float16)
        let mask = try MLMultiArray(shape: [1,1,64,1], dataType: .float16)
        tokens.withUnsafeMutableBytes { raw, strides in
            let buffer = raw.bindMemory(to: Float16.self)
            table.withUnsafeBytes { bytes in
                let rows = bytes.bindMemory(to: Float16.self)
                for channel in 0..<512 {
                    for position in 0..<64 {
                        let id = position < ids.count ? ids[position] : 0
                        buffer[channel * strides[1] + position * strides[3]] = rows[id * 512 + channel]
                    }
                }
            }
        }
        mask.withUnsafeMutableBytes { raw, strides in
            let buffer = raw.bindMemory(to: Float16.self)
            for i in 0..<64 { buffer[i * strides[2]] = i < ids.count ? 0 : -10000 }
        }
        let inputs = try MLDictionaryFeatureProvider(dictionary: ["tokens": tokens, "mask": mask])
        let result = try model.prediction(from: inputs)
        guard let output = result.featureValue(for: "encoded")?.multiArrayValue,
              output.dataType == .float16, output.shape == [1,512,1,64] else { throw CocoaError(.fileReadCorruptFile) }
        let stride = output.strides[1].intValue
        return output.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: Float16.self)
            return (0..<512).map { Float(buffer[$0 * stride]) }
        }
    }
}
