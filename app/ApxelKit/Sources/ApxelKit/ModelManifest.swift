import Foundation

/// One file a model is made of, and what it must be, byte for byte.
public struct ModelFile: Sendable, Hashable, Identifiable {
    /// The part the file plays. A chat model is made of the first three; the
    /// rest label what a speech model's loader reads.
    public enum Role: String, Sendable, Hashable {
        case weights, tokenizer, chatTemplate, config, speechTokenizer, projector
    }

    public let role: Role
    /// The file's path inside the model's folder. It may name a folder, as
    /// `speech_tokenizer/model.safetensors` does, because a loader reads its
    /// files from where its own layout puts them and the app places them there.
    public let path: String
    public let bytes: Int64
    public let sha256: String
    public var id: String { path }

    public init(role: Role, path: String, bytes: Int64, sha256: String) {
        self.role = role
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// The three files a chat model is made of, told apart by role.
public struct ChatFiles: Sendable, Hashable {
    public let weights: ModelFile
    public let tokenizer: ModelFile
    /// The template the engine renders every prompt with. It looks for this
    /// file next to the tokenizer and refuses to open the model without it.
    public let chatTemplate: ModelFile

    public init(weights: ModelFile, tokenizer: ModelFile, chatTemplate: ModelFile) {
        self.weights = weights
        self.tokenizer = tokenizer
        self.chatTemplate = chatTemplate
    }
}

/// One model the app knows how to deploy.
public struct ModelEntry: Sendable, Hashable, Identifiable {
    /// What the model is for. A chat model is opened and run turn by turn; a
    /// speech model speaks one sentence at a time and is never opened; a
    /// transcription model reads one WAV at a time and is never opened either.
    public enum Purpose: String, Sendable, Hashable {
        case chat, speech, transcription, classification, omni
    }

    public let id: String
    public let displayName: String
    public let purpose: Purpose
    /// Every file, in the order the deploy screen lists them.
    public let files: [ModelFile]

    public init(id: String, displayName: String, purpose: Purpose, files: [ModelFile]) {
        self.id = id
        self.displayName = displayName
        self.purpose = purpose
        self.files = files
    }

    /// The files a chat model is made of, or nil for a speech model. The engine
    /// refuses to open a model without all three.
    public var chat: ChatFiles? {
        guard purpose == .chat,
              let weights = file(.weights),
              let tokenizer = file(.tokenizer),
              let chatTemplate = file(.chatTemplate) else { return nil }
        return ChatFiles(weights: weights, tokenizer: tokenizer, chatTemplate: chatTemplate)
    }

    public func file(_ role: ModelFile.Role) -> ModelFile? {
        files.first { $0.role == role }
    }
}

public enum ModelManifest {
    /// The 15B mixture-of-experts model, the one the app exists for.
    public static let miniCPM5_15B = ModelEntry(
        id: "minicpm5-15b-a2.5b-q3-gud-lco",
        displayName: "MiniCPM5-15B-A2.5B",
        purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "MiniCPM5-15B-A2_5B-Q3_gud-LCO.gguf",
                      bytes: 6_819_610_624,
                      sha256: "eaf2ebe86871055a18785b2dc2ab57879db6da36bf6d01bf0a5742aef5870e17"),
            ModelFile(role: .tokenizer, path: "tokenizer.json",
                      bytes: 9_894_271,
                      sha256: "3e065a558a034185fe299917b398685c1facd0169a9eea1e629eb30c171fed81"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja",
                      bytes: 5_862,
                      sha256: "f921403fdf57b3c8ee5bfef4c8ede0260a80c89e1e4f51b2bf13f5fbdf707a55"),
        ])

    /// The text-to-speech model. Its folder holds two sets of weights, the
    /// talker's and the codec's, and the codec's sits in a folder of its own.
    public static let qwen3TTS = ModelEntry(
        id: "qwen3-tts-1.7b-customvoice",
        displayName: "Qwen3-TTS-1.7B",
        purpose: .speech,
        files: [
            ModelFile(role: .config, path: "config.json",
                      bytes: 4_908,
                      sha256: "17a07f527a1c25ea30b4e023a184482a23d3e279d697b1dc81b1bde498d29cf9"),
            ModelFile(role: .config, path: "generation_config.json",
                      bytes: 245,
                      sha256: "f1b90b4513f3b34c62851049e2492d7b4c5940daf1276f89c82b8ef04127f3aa"),
            ModelFile(role: .weights, path: "model.safetensors",
                      bytes: 3_833_402_552,
                      sha256: "38b1d5971bdbd982b561cccec982669a53b0537c3cf5e9bd4778ed07bb2f5137"),
            ModelFile(role: .tokenizer, path: "tokenizer_config.json",
                      bytes: 7_344,
                      sha256: "dc3c31c3bdaedd5016382bb3cbe07323026775ad51f5a4fb564505992ae4a670"),
            ModelFile(role: .tokenizer, path: "merges.txt",
                      bytes: 1_671_839,
                      sha256: "599bab54075088774b1733fde865d5bd747cbcc7a547c5bc12610e874e26f5e3"),
            ModelFile(role: .tokenizer, path: "vocab.json",
                      bytes: 2_776_833,
                      sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
            ModelFile(role: .speechTokenizer, path: "speech_tokenizer/config.json",
                      bytes: 2_336,
                      sha256: "ee65bb901c876664ab8707c487157aa1a6ee57c65969b28fb5ec9dc211e68167"),
            ModelFile(role: .speechTokenizer, path: "speech_tokenizer/model.safetensors",
                      bytes: 682_293_092,
                      sha256: "836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258"),
        ])

    /// The speech-to-text model. Its folder holds one set of weights, a config
    /// and the tiktoken file the whisper tokenizer reads; the family derives its
    /// language table from the tokenizer, so no language list is placed here.
    public static let whisperLargeV3Turbo = ModelEntry(
        id: "whisper-large-v3-turbo-4bit",
        displayName: "Whisper-Large-v3-Turbo",
        purpose: .transcription,
        files: [
            ModelFile(role: .config, path: "config.json",
                      bytes: 341,
                      sha256: "538e24557b8f9bc504700add5e7bbe32087c2353001ff563e64772ad4398671a"),
            ModelFile(role: .weights, path: "model.safetensors",
                      bytes: 463_462_982,
                      sha256: "e2d6146b49644c13ed7467060d3c43c402bbdfca1f01f1c21f6fbeda23b6567e"),
            ModelFile(role: .tokenizer, path: "multilingual.tiktoken",
                      bytes: 816_730,
                      sha256: "b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126"),
        ])

    public static let all: [ModelEntry] = [
        miniCPM5_15B, qwen3_06B, botPsy, lfm3Q4, lfm3, miniCPM5_2B, qwen3TTS, whisperLargeV3Turbo, d3, clef, lfm3Omni,
    ]

    public static func entry(id: String) -> ModelEntry? {
        all.first { $0.id == id }
    }

    /// What a launch that names no model runs: the first model of the kind the
    /// launch works with, so a chat launch gets the chat model the app exists for
    /// and a speech or transcription launch gets the one of that kind.
    public static func defaultEntry(for purpose: ModelEntry.Purpose) -> ModelEntry? {
        all.first { $0.purpose == purpose }
    }
}

/// A file as the digest check found it, next to what the manifest expected.
public struct DigestReport: Sendable, Hashable {
    public enum Verdict: Sendable, Hashable {
        case matches
        case differs
    }

    public let path: String
    public let expectedBytes: Int64
    public let actualBytes: Int64
    public let expectedSha256: String
    public let actualSha256: String
    public let verdict: Verdict

    /// What `actualSha256` holds when the size was wrong and nothing was hashed.
    public static let notComputed = "not computed: the size differs"

    /// False when the file was refused by its size and never hashed.
    public var wasHashed: Bool { actualSha256 != Self.notComputed }

    public init(path: String, expectedBytes: Int64, actualBytes: Int64,
                expectedSha256: String, actualSha256: String) {
        self.path = path
        self.expectedBytes = expectedBytes
        self.actualBytes = actualBytes
        self.expectedSha256 = expectedSha256
        self.actualSha256 = actualSha256
        self.verdict = (expectedBytes == actualBytes && expectedSha256 == actualSha256) ? .matches : .differs
    }

    /// What differs, in words a person can act on. Size is checked first: a
    /// truncated file is the common failure, and hashing 6.35 GiB only to learn
    /// the size was wrong would be waste.
    public var explanation: String {
        switch verdict {
        case .matches:
            return "\(path) matches the manifest: \(actualBytes) bytes, sha256 \(actualSha256)."
        case .differs:
            if expectedBytes != actualBytes {
                let difference = actualBytes - expectedBytes
                let sign = difference > 0 ? "+" : ""
                return "\(path) is refused: its size is \(actualBytes) bytes, the manifest expects "
                    + "\(expectedBytes) (\(sign)\(difference)). Its sha256 is \(actualSha256); "
                    + "the manifest expects \(expectedSha256)."
            }
            return "\(path) is refused: it has the expected size, \(actualBytes) bytes, but its sha256 is "
                + "\(actualSha256) and the manifest expects \(expectedSha256)."
        }
    }
}

/// The outcome of checking one imported file against what the manifest says it must be.
public struct FileCheck: Sendable, Hashable, Identifiable {
    public let file: ModelFile
    public let report: DigestReport
    public var id: String { file.id }

    public init(file: ModelFile, report: DigestReport) {
        self.file = file
        self.report = report
    }
}

/// The states a deployment is in. There is no "probably fine".
public enum DeploymentState: Sendable, Equatable {
    case nothingImported
    /// Bytes are moving or being hashed. What moves is in `ApxelModel.progress`.
    case importing
    /// The checks as they stand. Empty while the first file is still being hashed.
    case verifying([FileCheck])
    case refused([FileCheck])
    case placed

    public var isRefused: Bool {
        if case .refused = self { return true }
        return false
    }

    public var isPlaced: Bool {
        if case .placed = self { return true }
        return false
    }
}

/// Progress of an import, in bytes. `total` is 0 when the source did not say.
public struct ImportProgress: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable {
        case copying, verifying
    }

    public let phase: Phase
    public let path: String
    public let bytesDone: Int64
    public let total: Int64

    public init(phase: Phase, path: String, bytesDone: Int64, total: Int64) {
        self.phase = phase
        self.path = path
        self.bytesDone = bytesDone
        self.total = total
    }

    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(bytesDone) / Double(total)))
    }
}

/// What one file check costs and what it concluded, as the deploy screen shows it.
public struct FileVerification: Sendable, Hashable, Codable {
    public let path: String
    public let bytes: Int64
    public let sha256: String
    /// Wall clock of the sha256 over the staged file. The copy into staging
    /// is done before the clock starts, so this is not the import's time.
    public let seconds: Double

    public init(path: String, bytes: Int64, sha256: String, seconds: Double) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
        self.seconds = seconds
    }

    private enum Keys: String, CodingKey {
        case path, bytes, sha256, seconds
        /// The name this field had before a file could sit in a folder.
        case earlierName = "fileName"
    }

    /// A receipt this app wrote before it read paths named this field
    /// `fileName`. Reading that name keeps a model placed by the earlier build
    /// placed, instead of asking for 6.35 GiB to be imported again.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        path = try values.decodeIfPresent(String.self, forKey: .path)
            ?? values.decode(String.self, forKey: .earlierName)
        bytes = try values.decode(Int64.self, forKey: .bytes)
        sha256 = try values.decode(String.self, forKey: .sha256)
        seconds = try values.decode(Double.self, forKey: .seconds)
    }
}

/// Decides what a set of file checks means.
///
/// The functions are pure on purpose: they decide from the checks they are
/// given, so the same decision is made by the app, by the Mac driver and by
/// the tests.
public enum Deployment {
    /// `checks` as the app shows them: all matched, or all refused. A partial
    /// placement is never a state: one wrong file means nothing is placed.
    public static func state(checks: [FileCheck]) -> DeploymentState {
        let wrong = checks.filter { $0.report.verdict == .differs }
        return wrong.isEmpty ? .verifying(checks) : .refused(checks)
    }

    public static func reasons(checks: [FileCheck]) -> [String] {
        checks.filter { $0.report.verdict == .differs }.map(\.report.explanation)
    }
}
