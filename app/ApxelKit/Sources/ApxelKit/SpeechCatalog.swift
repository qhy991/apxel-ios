import Foundation

/// What the placed speech model's own `config.json` says it can speak: the
/// voices the engine accepts and the languages it accepts them in.
///
/// The engine reads the same table (`talker_config.spk_id`,
/// `talker_config.codec_language_id` and `talker_config.spk_is_dialect`) and
/// refuses a voice or a language the checkpoint does not hold. A list read from
/// the file can therefore never offer a choice the engine would refuse, which a
/// list written into the app could.
public struct SpeechCatalog: Sendable, Hashable {
    /// One voice, and the dialect it speaks when the request asks for Chinese
    /// or leaves the language to the model.
    public struct Voice: Sendable, Hashable, Identifiable {
        /// The engine's voice name, lowercase, as the config writes it.
        public let id: String
        /// The language row this voice's dialect comes from, or nil for a voice
        /// that speaks plain Chinese.
        public let dialect: String?

        public init(id: String, dialect: String?) {
            self.id = id
            self.dialect = dialect
        }
    }

    /// The file the engine's own loader reads the tables from.
    public static let fileName = "config.json"
    /// The language a request asks for when it does not name one.
    public static let autoLanguage = "auto"

    /// The requestable languages, `auto` first: every language id the config
    /// holds that is not a dialect. The engine's own rule is that a dialect
    /// comes with its voice, not with a language request.
    public let languages: [String]
    /// The voices, sorted by name.
    public let voices: [Voice]

    public init(languages: [String], voices: [Voice]) {
        self.languages = languages
        self.voices = voices
    }

    /// Reads the tables from a placed model's folder.
    ///
    /// Nil when the file is missing, is not JSON, or holds no voice table. An
    /// empty catalog would be a list of nothing to offer, and the screens say
    /// the model's config names no voices rather than offering the app's idea
    /// of a voice the engine would then refuse.
    public static func read(folder: URL) -> SpeechCatalog? {
        let url = folder.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let talker = document["talker_config"] as? [String: Any],
              let voicesRaw = talker["spk_id"] as? [String: Any],
              !voicesRaw.isEmpty,
              let languagesRaw = talker["codec_language_id"] as? [String: Any] else { return nil }

        // A voice the config marks with a dialect speaks it; `false` means it
        // does not, and a config that leaves the table out marks none.
        let dialects: [String: String] = (talker["spk_is_dialect"] as? [String: Any] ?? [:]).compactMapValues { value in
            guard let name = value as? String, !name.isEmpty else { return nil }
            return name.lowercased()
        }

        let voices = voicesRaw.keys.map { name in
            let id = name.lowercased()
            return Voice(id: id, dialect: dialects[id])
        }.sorted { $0.id < $1.id }

        let languages = languagesRaw.keys
            .map { $0.lowercased() }
            .filter { !$0.contains("dialect") }
            .sorted()
        return SpeechCatalog(languages: [autoLanguage] + languages, voices: voices)
    }

    /// The first voice of the catalog, for a screen that has no chosen one yet.
    public var firstVoice: Voice? { voices.first }

    /// Whether a name has the shape of a name the model's config holds, a voice
    /// or a language id: lowercase letters, digits, underscores and dashes, up
    /// to `longestName` characters. `--run` takes the narrower shape a file name
    /// may hold, which `LaunchName` checks.
    ///
    /// This is the shape, not the checkpoint's list: which names the checkpoint
    /// holds is read from its config, and the engine refuses one it does not
    /// hold in its own words.
    public static let longestName = 32

    public static func isConfigName(_ text: String) -> Bool {
        !text.isEmpty && text.count <= longestName
            && !text.contains { !($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}
