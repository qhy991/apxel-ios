import Testing

@testable import ApxelKit

@Suite("The tab bar follows what is placed")
struct TabSetTests {
    @Test("Assistant, Deploy and About are always there; the rest follow the model they work with")
    func tabsFollowWhatIsPlaced() {
        // Every placement combination, so a page that was there for the wrong
        // model shows: two kinds each placed or not, three kinds in all.
        for chatPlaced in [false, true] {
            for speechPlaced in [false, true] {
                for transcriptionPlaced in [false, true] {
                    let set = TabSet(chatPlaced: chatPlaced, speechPlaced: speechPlaced,
                                     transcriptionPlaced: transcriptionPlaced)
                    #expect(set.holds("Assistant"))
                    #expect(set.holds("Deploy"))
                    #expect(set.holds("About"))
                    #expect(set.holds("Chat") == chatPlaced)
                    #expect(set.holds("Capability") == chatPlaced)
                    #expect(set.holds("Speak") == speechPlaced)
                    #expect(set.holds("Transcribe") == transcriptionPlaced)
                }
            }
        }
    }

    @Test("A name that is not a page of the tab bar is not built, whatever is placed")
    func otherNamesAreNotPages() {
        let all = TabSet(chatPlaced: true, speechPlaced: true, transcriptionPlaced: true)
        // `Speech` and `Transcription` are the scripted pages' own titles, not
        // tabs of the bar.
        for page in ["Speech", "Transcription", "Transcribes", "Chats", "deploy", "", "Deploy "] {
            #expect(!all.holds(page))
        }
    }
}
