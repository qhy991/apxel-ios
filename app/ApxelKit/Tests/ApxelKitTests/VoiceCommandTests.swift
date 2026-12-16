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

    @Test func loopingTranscriptsStayEditableAndAreNeverAutoSubmitted() {
        for text in ["取消明晚8点的提醒取消明晚8点的提醒",
                     String(repeating: "帮我找一个下周四下午能用的半小时", count: 5) + "帮我",
                     "Do not send this email. DO NOT SEND THIS EMAIL!"] {
            var hold = VoiceCommand()
            hold.begin()
            _ = hold.release(recording: true, active: true)
            #expect(hold.resolve(text, active: true) == .review(text))
            #expect(hold.resolve(text, active: true) == .discard)
            hold.begin()
            _ = hold.release(recording: true, active: true)
            #expect(hold.finish(text, active: true) == nil)
        }
    }

    @Test func differentTimesOrAmountsCanStillSend() {
        for text in ["帮我记一笔26元，帮我记一笔27元", "明天上午三点，明天上午四点", "别发邮件，只起草一份回复"] {
            var hold = VoiceCommand()
            hold.begin()
            _ = hold.release(recording: true, active: true)
            #expect(hold.resolve(text, active: true) == .send(text))
        }
    }

    @Test func recoveryAlwaysNeedsApprovalAndRespectsPowerAndCancellation() async throws {
        let initial = VoiceCommand.Transcript("明天开会，别", complete: false)
        let alternative = VoiceCommand.Transcript("明天开会，别发邮件")
        let result = try await initial.recovering(seconds: 3, constrained: false) { alternative }
        #expect(result.text == alternative.text && result.original == initial.text)
        for transcript in [initial, result] {
            var hold = VoiceCommand()
            hold.begin()
            _ = hold.release(recording: true, active: true)
            #expect(hold.resolve(transcript, active: true) == .review(transcript.text))
            #expect(hold.resolve(transcript, active: true) == .discard)
        }
        for (input, duration, constrained) in [(initial, 3.0, true), (initial, 11.0, false),
                                                (alternative, 1.0, false), (result, 1.0, false)] {
            let value = try await input.recovering(seconds: duration, constrained: constrained) {
                Issue.record("Unexpected additional inference")
                return alternative
            }
            #expect(value == input)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await initial.recovering(seconds: 3, constrained: false) { throw CancellationError() }
        }
    }

    @Test func retryCannotReplaceAnOriginalWithAnotherLoopOrFailure() async throws {
        let original = VoiceCommand.Transcript("取消明晚8点的提醒取消明晚8点的提醒")
        let repeated = try await original.recovering(seconds: 2, constrained: false) {
            VoiceCommand.Transcript("提醒我订机票 提醒我订机票")
        }
        #expect(repeated == original)
        let failed = try await original.recovering(seconds: 2, constrained: false) { throw EngineError.notOpen }
        #expect(failed == original)
    }
}
