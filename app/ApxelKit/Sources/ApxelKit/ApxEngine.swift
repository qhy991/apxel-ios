import Foundation

/// One decode path of the engine, as `apxrun.h` numbers them.
public enum DecodeArm: Int32, CaseIterable, Sendable, Identifiable, Hashable {
    case forward = 0
    case sync = 1
    case device = 2

    public var id: Int32 { rawValue }

    /// The header's name for the arm. A name, not a sentence: the screens
    /// write the description in their own language.
    public var name: String {
        switch self {
        case .forward: return "forward"
        case .sync: return "sync"
        case .device: return "device"
        }
    }
}

/// What an open spent and placed. `mappedBytes` and `copiedBytes` are -1 when
/// the loader printed no mapping line: the screens then say "not measured".
public struct EngineOpenInfo: Sendable, Hashable {
    public let tokenizerSeconds: Double
    public let loadSeconds: Double
    public let fileBytes: Int64
    public let mappedBytes: Double
    public let copiedBytes: Double
    public let mappingLine: String?

    public init(tokenizerSeconds: Double, loadSeconds: Double, fileBytes: Int64,
                mappedBytes: Double, copiedBytes: Double, mappingLine: String?) {
        self.tokenizerSeconds = tokenizerSeconds
        self.loadSeconds = loadSeconds
        self.fileBytes = fileBytes
        self.mappedBytes = mappedBytes
        self.copiedBytes = copiedBytes
        self.mappingLine = mappingLine
    }
}

/// One arm's greedy continuation of a prompt, with a timestamp per token.
public struct BenchRun: Sendable, Hashable {
    public let arm: DecodeArm
    public let tokens: Int
    /// Call start to token 0, prefill included.
    public let firstTokenMs: Double
    public let kvMs: Double
    public let totalMs: Double
    public let ids: [UInt32]
    public let stampsMs: [Double]
    public let encodeMs: [Double]
    public let evalMs: [Double]

    public init(arm: DecodeArm, tokens: Int, firstTokenMs: Double, kvMs: Double, totalMs: Double,
                ids: [UInt32], stampsMs: [Double], encodeMs: [Double], evalMs: [Double]) {
        self.arm = arm
        self.tokens = tokens
        self.firstTokenMs = firstTokenMs
        self.kvMs = kvMs
        self.totalMs = totalMs
        self.ids = ids
        self.stampsMs = stampsMs
        self.encodeMs = encodeMs
        self.evalMs = evalMs
    }
}

/// One piece of a streamed reply. `text` is the whole reply so far, not a
/// delta, so a caller assigns it rather than appends it.
public struct StreamPiece: Sendable, Hashable {
    public let text: String
    public let done: Bool
    /// 1 for the first piece. The engine publishes one piece per token and a
    /// last one that repeats the finished reply, so `index - 1` is how many
    /// tokens the caller has been shown.
    public let index: Int

    public init(text: String, done: Bool, index: Int) {
        self.text = text
        self.done = done
        self.index = index
    }
}

/// What one chat turn cost.
public struct TurnStats: Sendable, Hashable {
    /// Generated tokens, the end-of-turn id included.
    public let tokens: Int
    /// Wall clock for the whole turn.
    public let seconds: Double
    /// -1 when nothing was produced.
    public let firstTokenSeconds: Double

    public init(tokens: Int, seconds: Double, firstTokenSeconds: Double) {
        self.tokens = tokens
        self.seconds = seconds
        self.firstTokenSeconds = firstTokenSeconds
    }
}

/// One speech request. The engine's contract takes a voice, a language, an
/// instruction and a seed; a sentence, a voice and a seed are what the app asks
/// with, and the rest are the contract's own defaults.
public struct SpeechRequest: Sendable, Hashable {
    public let text: String
    public let voice: String
    public let language: String
    public let instruction: String
    public let seed: UInt64

    public init(text: String, voice: String, language: String = "auto",
                instruction: String = "", seed: UInt64) {
        self.text = text
        self.voice = voice
        self.language = language
        self.instruction = instruction
        self.seed = seed
    }
}

/// One transcription request. The engine's call takes a WAV at the family's own
/// rate and an optional language hint; the app resamples the audio it owns to
/// that rate first, because the engine refuses a mismatch rather than guessing.
/// An empty `language` asks the family to detect the spoken language.
public struct TranscriptionRequest: Sendable, Hashable {
    public let wav: URL
    public let language: String

    public init(wav: URL, language: String) {
        self.wav = wav
        self.language = language
    }
}

public enum EngineError: Error, Sendable, Equatable {
    /// This build links no engine: the simulator build.
    case unavailable
    case notOpen
    /// The engine refused, in its own words.
    case refused(String)
    case badArguments(String)

    /// The words for a report or a log line, in English.
    public var message: String {
        switch self {
        case .unavailable: return "this build links no engine"
        case .notOpen: return "the model is not open"
        case .refused(let text), .badArguments(let text): return text
        }
    }
}

/// The engine as the screens see it. Every call that touches the model is
/// asynchronous, because the implementation drives the library on one thread of
/// its own and returns to the caller when that thread is done.
///
/// `onPiece` is called on the engine's thread.
public protocol ApxEngine: AnyObject, Sendable {
    func classify(json: String, count: Int, model: URL) async throws -> [Float]
    /// The library's `key=value` lines, or nil when there is no engine.
    func buildInfo() -> String?
    func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo
    func plan(_ text: String, tools: String, maxTokens: Int,
              onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats
    func send(_ text: String, maxTokens: Int,
              onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats
    /// Draws the last user turn again, in `text` when it is not nil, and
    /// replaces the reply it produced.
    func reroll(_ text: String?, maxTokens: Int,
                onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats
    /// Ends the running turn at its next token boundary. Safe from any thread.
    func stop()
    func setThinking(_ on: Bool)
    func reset()
    func turnCount() async throws -> Int
    func lastTokenIds() async throws -> [UInt32]
    func lastPromptIds() async throws -> [UInt32]
    func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int, engineTiming: Bool) async throws -> BenchRun
    /// Speaks one sentence with the model in `model`, and writes a 16-bit PCM
    /// WAV to `wav`. The engine appends its own report lines to `report`, so the
    /// caller reads the file for what it said. The number is the library's exit
    /// code: 0 for a WAV it wrote, 1 for a failure the report names, 2 for
    /// arguments it refused.
    ///
    /// A speech model is loaded for this call and released after it, so this
    /// needs no open chat and two calls may follow one another.
    func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32
    /// Reads one WAV with the model in `model` and writes the transcript to
    /// `text`, appending the engine's own report lines to `report`. The WAV must
    /// be uncompressed 16-bit PCM mono at the rate the family reports, which the
    /// app produces; the engine refuses anything else by name and never resamples
    /// what it is handed. An empty `request.language` asks the family to detect
    /// the spoken language. The number is the library's exit code: 0 for a
    /// transcript it wrote, 1 for a failure the report names, 2 for arguments it
    /// refused.
    ///
    /// A transcription model is loaded for this call and released after it, so
    /// this needs no open chat and two calls may follow one another.
    func transcribe(_ request: TranscriptionRequest, model: URL, text: URL, report: URL) async throws -> Int32
    func close()
}

/// What a build without the engine answers. Every screen shows its own "no
/// engine" text and no number; nothing here pretends to have measured anything.
public final class UnavailableEngine: ApxEngine {
    public init() {}

    public func buildInfo() -> String? { nil }

    public func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo {
        throw EngineError.unavailable
    }

    public func send(_ text: String, maxTokens: Int,
                     onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        throw EngineError.unavailable
    }

    public func reroll(_ text: String?, maxTokens: Int,
                       onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        throw EngineError.unavailable
    }

    public func stop() {}
    public func setThinking(_ on: Bool) {}
    public func reset() {}
    public func turnCount() async throws -> Int { throw EngineError.unavailable }
    public func lastTokenIds() async throws -> [UInt32] { throw EngineError.unavailable }
    public func lastPromptIds() async throws -> [UInt32] { throw EngineError.unavailable }

    public func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int,
                      engineTiming: Bool) async throws -> BenchRun {
        throw EngineError.unavailable
    }

    public func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32 {
        throw EngineError.unavailable
    }

    public func transcribe(_ request: TranscriptionRequest, model: URL, text: URL, report: URL) async throws -> Int32 {
        throw EngineError.unavailable
    }

    public func close() {}
}

/// The numbers the screens print. A number is always written with its unit.
public enum Format {
    public static func gib(_ bytes: Int64) -> String {
        String(format: "%.2f GiB", Double(bytes) / 1_073_741_824.0)
    }

    public static func bytes(_ bytes: Int64) -> String {
        bytes.formatted(.number)
    }

    public static func ms(_ value: Double) -> String {
        value >= 1000 ? String(format: "%.2f s", value / 1000) : String(format: "%.1f ms", value)
    }

    public static func seconds(_ value: Double) -> String {
        String(format: "%.2f s", value)
    }

    public static func rate(_ value: Double) -> String {
        String(format: "%.1f tok/s", value)
    }

    public static func megabytesPerSecond(_ value: Double) -> String {
        String(format: "%.1f MB/s", value / 1e6)
    }

    public static func percent(_ fraction: Double) -> String {
        String(format: "%.1f%%", fraction * 100)
    }
}

public extension ApxEngine {
    func plan(_ text: String, tools: String, maxTokens: Int,
              onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        throw EngineError.unavailable
    }

    func classify(json: String, count: Int, model: URL) async throws -> [Float] {
        throw EngineError.unavailable
    }
}
