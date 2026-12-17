import ApxelKit
import Foundation
import Testing

@Test func speechNeedsAPhraseAndContinuousTrailingSilence() {
    var endpoint = SpeechEndpoint()
    func update(_ db: Float) -> Bool { endpoint.update(decibels: db) }
    for sample: Float in [-75, -72, -20, -80, -80] { #expect(!update(sample)) }
    #expect(!endpoint.started)
    for _ in 0..<4 { #expect(!update(-21)) }
    #expect(endpoint.started)
    for _ in 0..<9 { #expect(!update(-70)) }
    #expect(!update(-20))
    for _ in 0..<9 { #expect(!update(-70)) }
    #expect(update(-70))
}

@Test func sceneChangeIgnoresNoiseAndNotObjects() {
    let still = Data(repeating: 80, count: 256*256*4)
    var next = Data(repeating: 86, count: still.count)
    #expect(!LiveInput.changed(next, since: still))
    next.replaceSubrange(0..<(256*16*4), with: Data(repeating: 200, count: 256*16*4))
    #expect(LiveInput.changed(next, since: still))
}

@Test func automaticPacingStopsAtHighPressure() {
    #expect(LiveInput.delay(thermal: .nominal, lowPower: false) == 0.4)
    #expect(LiveInput.delay(thermal: .fair, lowPower: true) == 3)
    #expect(LiveInput.delay(thermal: .serious, lowPower: false) == nil)
    #expect(LiveInput.delay(thermal: .critical, lowPower: true) == nil)
}

private func pcm(_ sample: Float, _ frames: Int) -> Data {
    Array(repeating: sample, count: frames).withUnsafeBytes { Data($0) }
}

@Test func interruptionPreservesOnsetAcrossTapSizes() throws {
    var tap = try #require(ReplyInterruption(rate: 48000))
    for _ in 0..<200 { tap.append(pcm(0.012, 1024)) }
    #expect(!tap.started)
    #expect(tap.samples.count == 24000 * 4)
    for _ in 0..<16 { tap.append(pcm(0.2, 1024)) }
    #expect(tap.started)
    #expect(tap.samples.contains(pcm(0.2, 12000)))
    for _ in 0..<43 { tap.append(pcm(0, 1024)) }
    #expect(!tap.finished)
    for _ in 0..<10 { tap.append(pcm(0, 1024)) }
    #expect(tap.finished)
    let result = tap.samples
    tap.append(pcm(1, 2048))
    #expect(tap.samples == result)
}

@Test func interruptionIsBoundedAndRejectsClicks() throws {
    #expect(ReplyInterruption(rate: .nan) == nil)
    #expect(ReplyInterruption(rate: 0) == nil)
    var tap = try #require(ReplyInterruption(rate: 16000))
    for _ in 0..<10 {
        tap.append(pcm(0.5, 1600))
        tap.append(pcm(0, 3200))
    }
    #expect(!tap.started)
    for _ in 0..<31 { tap.append(pcm(0.5, 16000)) }
    #expect(tap.finished)
    #expect(tap.samples.count == 30 * 16000 * 4)
}

@Test func sustainedHeatSlowsAutomaticTurnsAndRecovers() {
    var pacing = AutomaticPacing()
    #expect(pacing.delay(thermal: .fair, lowPower: false, now: 100) == 1.2)
    #expect(pacing.delay(thermal: .fair, lowPower: false, now: 140) == 1.6)
    #expect(pacing.delay(thermal: .fair, lowPower: false, now: 190) == 2.4)
    #expect(pacing.delay(thermal: .fair, lowPower: true, now: 200) == 3)
    #expect(pacing.delay(thermal: .nominal, lowPower: false, now: 230) == 0.4)
    #expect(pacing.delay(thermal: .fair, lowPower: false, now: 231) == 1.2)
    #expect(pacing.delay(thermal: .serious, lowPower: true, now: 232) == nil)
}

@Test func liveSpeechWaitsForRealPausesAndRearms() throws {
    var detector = try #require(CallSpeech(rate: 16000))
    var events = [CallSpeech.Event]()
    func feed(_ level: Float, _ milliseconds: Int, playing: Bool = false) {
        events += detector.append(pcm(level, 16 * milliseconds), playing: playing)
    }
    for _ in 0..<15 { feed(0.011, 500) } // sustained background
    #expect(events.isEmpty)
    feed(0.22, 140)
    feed(0.011, 360)
    feed(0.09, 180)
    feed(0.011, 540)
    #expect(events.count == 1)
    feed(0.011, 20)
    #expect(events.count == 2)
    guard case .utterance(let turn) = events.last else { Issue.record("no completed turn"); return }
    #expect(turn.contains(pcm(0.22, 2000)))
    #expect(turn.contains(pcm(0.09, 1600)))
    feed(0, 300)
    feed(0.2, 300)
    feed(0, 600)
    #expect(events.count == 4)
}

@Test func liveSpeechCanInterruptButRejectsShortClicksAndLowEcho() throws {
    var detector = try #require(CallSpeech(rate: 48000))
    for _ in 0..<300 { #expect(detector.append(pcm(0.014, 1024), playing: true).isEmpty) }
    #expect(detector.append(pcm(0.8, 1920), playing: true).isEmpty)
    #expect(detector.append(pcm(0, 9600), playing: true).isEmpty)
    let events = detector.append(pcm(0.1, 12000), playing: true)
    guard case .began = events.first else { Issue.record("missed interruption"); return }
    #expect(detector.append(pcm(0, 30000), playing: false).count == 1)
    #expect(CallSpeech(rate: .infinity) == nil)
}

@Test func liveSpeechHasBoundedTurnsAndPreservesBriefSpeech() throws {
    var detector = try #require(CallSpeech(rate: 24000))
    var lengths = [Int]()
    for _ in 0..<31 {
        for event in detector.append(pcm(0.15, 24000), playing: false) {
            if case .utterance(let data) = event { lengths.append(data.count) }
        }
    }
    #expect(lengths.count == 1)
    #expect(lengths.first ?? 0 <= 30 * 24000 * 4)
}
