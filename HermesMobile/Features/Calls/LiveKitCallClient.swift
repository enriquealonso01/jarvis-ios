import AVFoundation
import Foundation
import LiveKit

/// What a LiveKit call tells CallManager, on the main actor. CallManager ignores a client it no
/// longer holds.
@MainActor
protocol LiveKitCallClientDelegate: AnyObject {
    /// The agent's `lk.agent.state` as a `CallManager.callState` (after the call was answered).
    func liveKitCall(_ client: LiveKitCallClient, didChangeCallState callState: String)
    /// The agent's current line, from the `lk.transcription` text streams.
    func liveKitCall(_ client: LiveKitCallClient, didTranscribe line: String)
    /// How loud the agent is, 0...1, about ten times a second while its audio plays.
    func liveKitCall(_ client: LiveKitCallClient, didMeasureAgentLevel level: Double)
    /// The agent left or the room closed after the call was answered.
    func liveKitCall(_ client: LiveKitCallClient, didEnd reason: String)
}

enum LiveKitCallError: LocalizedError {
    case agentDidNotAnswer
    case ended(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .agentDidNotAnswer: return "JARVIS didn't answer."
        case .ended(let why): return why
        case .cancelled: return "The call was ended."
        }
    }
}

/// One JARVIS call over LiveKit (design 4.7): `/voice/token` gives a one-use room, the phone joins
/// it, publishes the microphone at once and plays the agent; the call counts as answered when the
/// agent's `lk.agent.state` first says listening, thinking or speaking (it may open with a line
/// before it listens). The SDK never configures the AVAudioSession (CallKit and CallManager own
/// it) and its audio engine runs only between CallKit's didActivate and didDeactivate.
@MainActor
final class LiveKitCallClient: CallMediaClient {
    static let transcriptionTopic = "lk.transcription"
    /// The agent must answer within this long of joining the room.
    static let answerDeadline: TimeInterval = 10

    weak var delegate: LiveKitCallClientDelegate?
    private(set) var isMuted = false
    private(set) var isHeld = false
    /// The agent's state as a call state, once it answered.
    private(set) var liveCallState: String?

    private let config: JarvisVoiceConfig
    private let observer: RoomObserver
    private let meter: AgentLevelMeter
    private let room: Room
    private var callID: String?
    private var agentTrack: RemoteAudioTrack?
    private var transcript = JarvisTranscriptLine()
    private var isStarting = false
    private var earlyEnd: String?
    private var isClosed = false
    private var hangupSent = false
    private var micPublished = false
    private var micChange: Task<Void, Never>?

    init(config: JarvisVoiceConfig) {
        self.config = config
        let observer = RoomObserver()
        self.observer = observer
        meter = AgentLevelMeter()
        room = Room(delegate: observer)
        observer.client = self
        // The observer's weak reference reaches this client from the audio thread.
        meter.onLevel = { level in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { observer.client?.agentLevelMeasured(level) }
            }
        }
    }

    // MARK: Audio engine (all calls, set from CallManager's CallKit callbacks)

    nonisolated private static let engineQueue = DispatchQueue(label: "jarvis.livekit.engine")

    /// Once per launch, before any room: the SDK must not touch the AVAudioSession, its engine stays
    /// off until CallKit activates audio, and mute flips no system sound and no session.
    nonisolated static func prepareAtLaunch() {
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
        do { try AudioManager.shared.setEngineAvailability(.none) } catch {
            JarvisClientLog.trace("call: LiveKit engine off at launch failed: \(error.localizedDescription)")
        }
        do { try AudioManager.shared.set(microphoneMuteMode: .inputMixer) } catch {
            JarvisClientLog.trace("call: LiveKit mute mode failed: \(error.localizedDescription)")
        }
    }

    /// CallKit activated the call's audio and CallManager configured the session: the engine may run.
    nonisolated static func audioSessionDidActivate() {
        engineQueue.async {
            do { try AudioManager.shared.setEngineAvailability(.default) } catch {
                JarvisClientLog.trace("call: LiveKit engine on failed: \(error.localizedDescription)")
            }
        }
    }

    /// CallKit took the audio away (end, hold, interruption): the engine stops.
    nonisolated static func audioSessionDidDeactivate() {
        engineQueue.async {
            do { try AudioManager.shared.setEngineAvailability(.none) } catch {
                JarvisClientLog.trace("call: LiveKit engine off failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Call

    /// Asks the host for a room, joins it, publishes the microphone and waits for the agent to
    /// answer (at most `answerDeadline` after joining). Throws the reason the call screen shows.
    func start(reason: String, chat: CallChatLink? = nil) async throws {
        isStarting = true
        defer { isStarting = false }
        let grant = try await JarvisVoiceAPI.requestGrant(reason: reason, chat: chat, path: config.tokenPath)
        callID = grant.callID
        try checkStillWanted()
        try await room.registerTextStreamHandler(for: Self.transcriptionTopic) { [weak self] reader, sender in
            let segment = reader.info.attributes["lk.segment_id"] ?? reader.info.id
            let stream = reader.info.id
            let from = sender.stringValue
            for try await chunk in reader where !chunk.isEmpty {
                await self?.received(chunk, segment: segment, stream: stream, from: from)
            }
        }
        try await room.connect(url: grant.url, token: grant.token)
        try checkStillWanted()
        // Published at once so his first words are not lost; the engine starts when CallKit activates audio.
        let wanted = !(isMuted || isHeld)
        try await room.localParticipant.setMicrophone(enabled: wanted)
        micPublished = true
        if wanted != !(isMuted || isHeld) { applyMicrophone() }
        // The agent may have joined first.
        for participant in room.remoteParticipants.values where participant.kind == .agent {
            agentStateChanged(participant.attributes[JarvisAgentState.attribute])
            for publication in participant.audioTracks {
                if let track = publication.track as? RemoteAudioTrack { agentAudioSubscribed(track) }
            }
        }
        let deadline = Date().addingTimeInterval(Self.answerDeadline)
        while liveCallState == nil {
            if let earlyEnd { throw LiveKitCallError.ended(earlyEnd) }
            try checkStillWanted()
            if Date() > deadline { throw LiveKitCallError.agentDidNotAnswer }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyMicrophone()
    }

    func setHeld(_ held: Bool) {
        isHeld = held
        applyMicrophone()
    }

    /// Leaves the room and tells the host (`/voice/hangup`), which deletes it.
    func hangup() {
        guard !isClosed else { return }
        isClosed = true
        closeMedia()
    }

    // MARK: Private

    private func checkStillWanted() throws {
        guard isClosed else { return }
        sendHangupOnce()
        throw LiveKitCallError.cancelled
    }

    private func closeMedia() {
        agentTrack?.remove(audioRenderer: meter)
        agentTrack = nil
        micChange?.cancel()
        let room = room
        Task { await room.disconnect() }
        sendHangupOnce()
    }

    private func sendHangupOnce() {
        guard let callID, !hangupSent else { return }
        hangupSent = true
        let path = config.hangupPath
        Task { await JarvisVoiceAPI.hangup(callID: callID, path: path) }
    }

    /// Mute and hold both gate the published microphone (mute mode `inputMixer`: no system sound,
    /// no session change). Changes run in order.
    private func applyMicrophone() {
        guard micPublished, !isClosed else { return }
        let enabled = !(isMuted || isHeld)
        let previous = micChange
        let participant = room.localParticipant
        micChange = Task {
            await previous?.value
            do { try await participant.setMicrophone(enabled: enabled) } catch {
                JarvisClientLog.trace("call: microphone \(enabled ? "on" : "off") failed: \(error.localizedDescription)")
            }
        }
    }

    private func received(_ chunk: String, segment: String, stream: String, from sender: String) {
        // His own words come back under his identity; the screen shows JARVIS's.
        guard !isClosed, sender != room.localParticipant.identity?.stringValue else { return }
        delegate?.liveKitCall(self, didTranscribe: transcript.add(chunk: chunk, segmentID: segment, streamID: stream))
    }

    fileprivate func agentLevelMeasured(_ level: Double) {
        guard !isClosed else { return }
        delegate?.liveKitCall(self, didMeasureAgentLevel: level)
    }

    fileprivate func agentStateChanged(_ state: String?) {
        guard !isClosed, let callState = JarvisAgentState.callState(for: state) else { return }
        liveCallState = callState
        if !isStarting { delegate?.liveKitCall(self, didChangeCallState: callState) }
    }

    fileprivate func agentAudioSubscribed(_ track: RemoteAudioTrack) {
        guard !isClosed, agentTrack !== track else { return }
        agentTrack?.remove(audioRenderer: meter)
        agentTrack = track
        track.add(audioRenderer: meter)
    }

    fileprivate func remoteEnded(_ why: String) {
        guard !isClosed else { return }
        if isStarting {
            earlyEnd = earlyEnd ?? why
            return
        }
        isClosed = true
        closeMedia()
        delegate?.liveKitCall(self, didEnd: why)
    }
}

/// The room's events, from the SDK's threads to the client on the main queue, in order.
private final class RoomObserver: NSObject, RoomDelegate, @unchecked Sendable {
    weak var client: LiveKitCallClient?

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        guard participant.kind == .agent else { return }
        let state = participant.attributes[JarvisAgentState.attribute]
        onMain { $0.agentStateChanged(state) }
    }

    func room(_ room: Room, participant: Participant, didUpdateAttributes attributes: [String: String]) {
        guard participant.kind == .agent else { return }
        let state = participant.attributes[JarvisAgentState.attribute]
        onMain { $0.agentStateChanged(state) }
    }

    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        guard participant.kind == .agent, let track = publication.track as? RemoteAudioTrack else { return }
        onMain { $0.agentAudioSubscribed(track) }
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        guard participant.kind == .agent else { return }
        onMain { $0.remoteEnded("JARVIS left the call.") }
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        let why = error.map { "The call dropped: \($0.localizedDescription)" } ?? "The call ended."
        onMain { $0.remoteEnded(why) }
    }

    private func onMain(_ body: @escaping @MainActor @Sendable (LiveKitCallClient) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let client = self.client { body(client) }
            }
        }
    }
}

/// The agent's voice level for the Aura: the peak of its decoded audio, 0...1 (what the WebRTC
/// path's inbound `audioLevel` reports), at most every 100 ms.
private final class AgentLevelMeter: NSObject, AudioRenderer, @unchecked Sendable {
    var onLevel: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    private var lastSent: TimeInterval = 0

    func render(pcmBuffer: AVAudioPCMBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        let due = lock.withLock { () -> Bool in
            guard now - lastSent >= 0.1 else { return false }
            lastSent = now
            return true
        }
        guard due else { return }
        onLevel?(Self.peak(of: pcmBuffer))
    }

    private static func peak(of buffer: AVAudioPCMBuffer) -> Double {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        var peak: Float = 0
        if let channels = buffer.floatChannelData {
            let samples = channels[0]
            for index in 0..<frames { peak = max(peak, abs(samples[index])) }
        } else if let channels = buffer.int16ChannelData {
            let samples = channels[0]
            for index in 0..<frames { peak = max(peak, abs(Float(samples[index]) / 32768)) }
        }
        return Double(min(1, peak))
    }
}
