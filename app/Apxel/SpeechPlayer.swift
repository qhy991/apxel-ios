import AVFoundation
import Foundation
import Observation

/// Plays the WAV a speech run wrote: 24 kHz mono 16-bit PCM, which
/// `AVAudioPlayer` reads as it stands.
///
/// The session is set to playback, so the clip is audible with the phone's
/// silent switch on: a person who taps Play asks to hear it. The session is
/// handed back to the system when the clip ends or the page stops it.
@MainActor
@Observable
final class SpeechPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    /// Why the last play did not start, in the system's own words.
    private(set) var failure: String?
    @ObservationIgnored private var player: AVAudioPlayer?

    func play(_ url: URL) {
        stop()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            guard audio.play() else {
                failure = "the system did not start playing \(url.lastPathComponent)"
                return
            }
            player = audio
            isPlaying = true
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Stops the clip and hands the audio session back to the system.
    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    /// The clip's own end, which comes on the main thread: the player is
    /// stopped from here so the button goes back to Play on its own.
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
