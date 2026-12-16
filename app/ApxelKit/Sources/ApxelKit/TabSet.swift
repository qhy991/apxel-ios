/// Which pages the tab bar holds, from what is placed on the phone.
///
/// Assistant, Deploy and About are always there: what to do, and what this build is. The
/// pages that talk to a model need that model placed first, so the tab bar
/// follows the phone: a chat model is opened and decoded turn by turn, a speech
/// model speaks one sentence at a time and is never opened, and a transcription
/// model reads one WAV at a time and is never opened either. A page that would
/// have nothing to work with is not built.
///
/// The names are the pages' own, the same strings a launch passes to `--tab`
/// and the tags the tab bar uses.
public struct TabSet: Sendable, Hashable {
    public let chatPlaced: Bool
    public let speechPlaced: Bool
    public let transcriptionPlaced: Bool

    public init(chatPlaced: Bool, speechPlaced: Bool, transcriptionPlaced: Bool) {
        self.chatPlaced = chatPlaced
        self.speechPlaced = speechPlaced
        self.transcriptionPlaced = transcriptionPlaced
    }

    /// Whether the page is built with what is placed. A page the launch does not
    /// name is not one of the tab bar's, and asking for it is a mistake in the
    /// caller rather than a missing placement.
    public func holds(_ page: String) -> Bool {
        switch page {
        case "Assistant", "Deploy", "About": return true
        case "Chat", "Capability": return chatPlaced
        case "Speak": return speechPlaced
        case "Transcribe": return transcriptionPlaced
        default: return false
        }
    }
}
