import ApxelKit
import Foundation
import Testing

@Test func growingRecordingIgnoresUnfinishedLengthAndPartialSample() {
    var wav = Data("RIFF....WAVEJUNK".utf8) + Data([1,0,0,0,42,0])
    wav += Data("fmt ".utf8) + Data([16,0,0,0,1,0,1,0,128,62,0,0,0,125,0,0,2,0,16,0])
    wav += Data("data".utf8) + Data([0,0,0,0])
    for end in 0...wav.count { #expect(RecordingPrefix.samples(wav.prefix(end)) == nil) }
    wav += Data([0,128,0,0,0,64,42])
    let expected = [Float(-1), 0, 0.5].withUnsafeBytes { Data($0) }
    #expect(RecordingPrefix.samples(wav) == expected)
    wav[32] = 2
    #expect(RecordingPrefix.samples(wav) == nil)
}
