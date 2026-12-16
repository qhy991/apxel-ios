import Foundation

public struct Classification: Sendable {
    public let labels: [String]
    public let json: String

    public init?(entry: ModelEntry, text: String, labels: String) {
        let options = labels.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard entry.purpose == .classification, (2...8).contains(options.count),
              Set(options).count == options.count, options.allSatisfy({ $0.count <= 60 }),
              !input.isEmpty, input.count <= 1000 else { return nil }
        // Both loaders use sorted criteria keys. Stable IDs preserve the user's order.
        let criteria = Dictionary(uniqueKeysWithValues: zip("ABCDEFGH".map(String.init), options))
        let question: [String: Any] = ["type": "choice", "instructions": "Which category best fits this text?",
                                       "criteria": criteria]
        var request: [String: Any] = ["state": input]
        if entry == ModelManifest.clef {
            request["questions"] = ["category": question]
        } else {
            request["question"] = question
        }
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: .sortedKeys) else { return nil }
        self.json = String(decoding: data, as: UTF8.self)
        self.labels = options
    }
}
