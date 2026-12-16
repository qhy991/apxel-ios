import ApxelKit
import Testing

@Suite("Hold to talk")
struct VoiceCommandTests {
    @Test func releaseSubmitsExactlyOnce() {
        var hold = VoiceCommand()
        hold.begin()
        #expect(hold.finish("premature", active: true) == nil)
        #expect(hold.release(recording: true, active: true) == true)
        #expect(hold.release(recording: true, active: true) == false)
        #expect(hold.finish("  明天下午三点提醒我取快递\n", active: true) == "明天下午三点提醒我取快递")
        #expect(hold.finish("repeat", active: true) == nil)
        #expect(hold.phase == .idle)
    }

    @Test func slidingAcrossTheBoundary() {
        var hold = VoiceCommand()
        hold.begin()
        hold.move(up: 60)
        hold.move(up: 54)
        #expect(hold.phase == .cancelling)
        #expect(hold.release(recording: true, active: true) == false)
        #expect(hold.finish("cancelled", active: true) == nil)
        hold.begin()
        hold.move(up: 100)
        hold.move(up: 12)
        #expect(hold.phase == .holding)
        #expect(hold.release(recording: true, active: true) == true)
        #expect(hold.finish("继续", active: true) == "继续")
    }

    @Test func releaseBeforePermissionOrInBackground() {
        for (recording, active) in [(false, true), (true, false)] {
            var hold = VoiceCommand()
            hold.begin()
            #expect(hold.release(recording: recording, active: active) == false)
            #expect(hold.phase == .idle)
            #expect(hold.finish("no", active: true) == nil)
        }
    }

    @Test func cancelAndEmptyTranscriptsNeverSubmit() {
        var hold = VoiceCommand()
        for i in 0..<3 {
            hold.begin()
            #expect(hold.release(recording: true, active: true) == true)
            if i == 0 { hold.cancel() }
            #expect(hold.finish(i == 1 ? " \n " : "do not send", active: i != 2) == nil)
            #expect(hold.phase == .idle)
        }
    }
}
