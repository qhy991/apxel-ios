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
