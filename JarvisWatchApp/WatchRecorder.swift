import AVFoundation
import Foundation

/// What the note screen records with, so the smoke can stand in for a microphone the simulator
/// does not have. One recorder makes one clip.
@MainActor
protocol WatchNoteRecording: AnyObject {
    /// The recording ended without `stop()`: a call took the microphone, or the longest note was
    /// reached. The clip is whole up to there; `stop()` still closes it.
    var onEnded: (() -> Void)? { get set }
    /// Asks for the microphone the first time; afterwards answers at once.
    func requestPermission() async -> Bool
    func start(writingTo url: URL) throws
    /// Closes the clip, and says how many seconds it holds.
    func stop() -> TimeInterval
}

enum WatchRecorderError: Error {
    /// `AVAudioRecorder.record()` said no without saying why.
    case refused
}

/// The Watch's microphone, to an AAC `.m4a` the JARVIS host's transcription takes, as the phone's
/// own voice notes are. Mono at speech quality: a minute is about a quarter of a megabyte.
@MainActor
final class WatchRecorder: NSObject, WatchNoteRecording, AVAudioRecorderDelegate {
    /// The longest note. A Watch left recording in a pocket stops here.
    static let longest: TimeInterval = 300

    static let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: 16_000.0,
        AVNumberOfChannelsKey: 1,
        AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
    ]

    var onEnded: (() -> Void)?
    private var recorder: AVAudioRecorder?
    private var startedAt = Date()
    private var interruptions: (any NSObjectProtocol)?

    func requestPermission() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    func start(writingTo url: URL) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default)
        // The haptic that says "speak" would otherwise be swallowed by the open microphone.
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        do {
            let recorder = try AVAudioRecorder(url: url, settings: Self.settings)
            recorder.delegate = self
            guard recorder.record(forDuration: Self.longest) else { throw WatchRecorderError.refused }
            self.recorder = recorder
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        startedAt = Date()
        interruptions = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            Task { @MainActor in self?.onEnded?() }
        }
    }

    func stop() -> TimeInterval {
        onEnded = nil
        if let interruptions { NotificationCenter.default.removeObserver(interruptions) }
        interruptions = nil
        guard let recorder else { return 0 }
        self.recorder = nil
        // Read before stopping: a stopped recorder reports zero, as one that reached its longest does.
        let counted = recorder.currentTime
        recorder.delegate = nil
        recorder.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return counted > 0 ? counted : min(Date().timeIntervalSince(startedAt), Self.longest)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in self.onEnded?() }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        Task { @MainActor in self.onEnded?() }
    }
}
