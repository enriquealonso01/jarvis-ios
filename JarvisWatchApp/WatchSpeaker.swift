import AVFoundation
import Observation

/// Reads JARVIS's messages aloud on the Watch with the system's voice, one at a time.
@MainActor @Observable
final class WatchSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    /// The message being read, for its button to offer Stop.
    private(set) var speakingID: String?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    /// The reading `speakingID` names: the end of an earlier one, which arrives late, is not its end.
    @ObservationIgnored private var current: ObjectIdentifier?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ message: WatchChatMessage) {
        synthesizer.stopSpeaking(at: .immediate)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: message.text)
        current = ObjectIdentifier(utterance)
        speakingID = message.id
        synthesizer.speak(utterance)
    }

    func stop() {
        guard speakingID != nil else { return }
        synthesizer.stopSpeaking(at: .immediate)
        finished()
    }

    private func ended(_ utterance: ObjectIdentifier) {
        if utterance == current { finished() }
    }

    /// Whatever was playing before comes back up.
    private func finished() {
        current = nil
        speakingID = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.ended(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.ended(id) }
    }
}
