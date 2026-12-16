import Foundation

/// The languages the transcription family accepts, mirroring the family's own
/// table.
///
/// The whisper family advertises these codes through its contract and turns a
/// hint that is not one of them into a failure that names the code, so the app
/// offers exactly this set and never a hint the engine would refuse. Unlike the
/// speech model, the checkpoint's own files do not carry this table: the codes
/// live in the family, whose tokenizer derives them from the reference's
/// `LANGUAGES` order, not in `config.json` or in `multilingual.tiktoken`. So the
/// list is carried here, copied from the family and pinned by a test, and the
/// engine remains the one that refuses anything else.
public enum TranscriptionLanguages {
    /// The hint that asks the family to detect the spoken language. The engine
    /// takes an empty string for detection, which `TranscriptionPlan` maps it to.
    public static let auto = "auto"

    /// The 100 codes the family's contract lists, in its own order. `en` first,
    /// `yue` last, taken from the tokenizer's language table (see the facts
    /// file's `language order` line).
    public static let codes: [String] = [
        "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr",
        "pl", "ca", "nl", "ar", "sv", "it", "id", "hi", "fi", "vi",
        "he", "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no",
        "th", "ur", "hr", "bg", "lt", "la", "mi", "ml", "cy", "sk",
        "te", "fa", "lv", "bn", "sr", "az", "sl", "kn", "et", "mk",
        "br", "eu", "is", "hy", "ne", "mn", "bs", "kk", "sq", "sw",
        "gl", "mr", "pa", "si", "km", "sn", "yo", "so", "af", "oc",
        "ka", "be", "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo",
        "ht", "ps", "tk", "nn", "mt", "sa", "lb", "my", "bo", "tl",
        "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su", "yue",
    ]

    /// What a screen offers: the detect hint first, then every code the family
    /// holds, so `auto` is the first row.
    public static var requestable: [String] { [auto] + codes }

    /// Whether a hint is one the family accepts: the detect hint, or a code the
    /// family's contract lists. A hint outside this set is refused here, so the
    /// page cannot offer one the engine would only then refuse.
    public static func isHint(_ text: String) -> Bool {
        text == auto || codes.contains(text)
    }
}
