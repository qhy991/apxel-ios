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
        play { try AVAudioPlayer(contentsOf: url) }
    }

    func play(data: Data) {
        play { try AVAudioPlayer(data: data) }
    }

    private func play(_ makePlayer: () throws -> AVAudioPlayer) {
        stop()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            let audio = try makePlayer()
            audio.delegate = self
            guard audio.play() else {
                stop()
                failure = word("Could not start playback.")
                return
            }
            player = audio
            isPlaying = true
            failure = nil
        } catch {
            stop()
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
        let id = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == id { self.stop() }
        }
    }
}
