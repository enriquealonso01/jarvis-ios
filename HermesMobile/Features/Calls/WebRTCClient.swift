import Foundation
import WebRTC
import AVFoundation

/// Ported unchanged in behavior from the JARVIS v1 app (branch `main`, proven on device):
/// native WebRTC client against the voice gateway's offer/answer
/// endpoint — the exact same surface the Control Center orb uses
/// (POST {gateway_ws}/api/offer with {sdp, type} → {sdp, type: "answer"}).
///
/// The gateway runs aiortc (SmallWebRTC). We use the Google WebRTC STS pod so
/// SDP munging needs are zero: audio-only, STUN from the answer, done.
final class WebRTCClient: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, @unchecked Sendable {
    private var factory: RTCPeerConnectionFactory!
    private var pc: RTCPeerConnection?
    private var localAudioTrack: RTCAudioTrack?
    private let queue = DispatchQueue(label: "jarvis.webrtc")
    private var pcID: String?
    private var baseURL: String = ""
    private(set) var connected = false

    /// Native-call-screen mute (CallKit CXSetMutedCallAction): disables the
    /// local mic track so nothing is captured, while the call stays fully
    /// connected (downlink audio keeps flowing — WhatsApp behavior).
    private(set) var isMuted = false
    /// Held via the native UI (CXSetHeldCallAction). CallKit deactivates the
    /// audio session itself on hold; we only gate the mic track so an unhold
    /// glitch can never leak mic audio while held.
    private(set) var isHeld = false

    /// Mute/unmute the mic. Idempotent; safe before the track exists (the
    /// flag still sticks and is applied when the track is created).
    func setMuted(_ muted: Bool) {
        isMuted = muted
        localAudioTrack?.isEnabled = !muted && !isHeld
    }

    /// Hold/unhold. CallKit owns the audio-session deactivation for holds;
    /// we gate the mic track (belt-and-suspenders — see isHeld above).
    func setHeld(_ held: Bool) {
        isHeld = held
        localAudioTrack?.isEnabled = !held && !isMuted
    }

    typealias TokenProvider = @Sendable () async throws -> String
    private var tokenProvider: TokenProvider!

    /// App data channel (label "app") — the same channel the CC voice page
    /// creates. The gateway's session pushes hello/state/transcript/metrics
    /// JSON over it and expects a literal "ping" string every ~1s as liveness.
    private var appChannel: RTCDataChannel?
    private var pingTimer: DispatchSourceTimer?
    /// Called (off-main) for every JSON app message the gateway sends.
    var onAppMessage: (@Sendable ([String: Any]) -> Void)?
    /// Inbound speech level, 0...1, about ten times a second while the remote audio track is live.
    var onRemoteAudioLevel: (@Sendable (Float) -> Void)?
    /// Called (off-main) when the peer connection reaches a terminal ICE
    /// state (failed/disconnected/closed) after connect — CallManager turns
    /// this into callState "failed: …" + a missed/failed log stamp instead of
    /// sitting in "connecting" forever.
    var onConnectionFailed: (@Sendable (String) -> Void)?
    /// Fired once when ICE first reaches connected/completed.
    var onConnected: (@Sendable () -> Void)?
    private var connectedFired = false
    /// Mid-call drop detection: ICE `.disconnected` AFTER we were connected
    /// is transient (network blip, Wi-Fi→cellular). Start a grace timer; if
    /// ICE returns to connected within it, cancel — otherwise the call is a
    /// dead line and must fail instead of showing "active" forever.
    private var disconnectGrace: DispatchSourceTimer?
    /// How long ICE may stay `.disconnected` before we declare the call dead.
    static let disconnectGraceSeconds: Int = 10

    nonisolated(unsafe) static var sharedFactory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let enc = RTCDefaultVideoEncoderFactory()
        let dec = RTCDefaultVideoDecoderFactory()
        return RTCPeerConnectionFactory(encoderFactory: enc, decoderFactory: dec)
    }()

    nonisolated(unsafe) static var activeAudioSession: AVAudioSession?

    /// Ask for mic permission BEFORE creating the offer. Without this the
    /// prompt can surface mid-call (or be silently denied after a prior
    /// rejection) and the call runs one-way / dead. Returns true if the mic
    /// is usable.
    static func ensureMicrophonePermission() async -> Bool {
        // iOS 17+: AVAudioApplication.requestRecordPermission is the
        // non-deprecated API; fall back to AVAudioSession's for older sims.
        if #available(iOS 17.0, *) {
            let granted: Bool = await withCheckedContinuation { cont in
                AVAudioApplication.requestRecordPermission { ok in cont.resume(returning: ok) }
            }
            guard granted else { return false }
        } else {
            let granted: Bool = await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { ok in cont.resume(returning: ok) }
            }
            guard granted else { return false }
        }
        // Pre-warm the session so the first audio unit start happens with
        // permission already granted and the category set.
        // NOTE: options here MUST match activateAudioSession (incl.
        // .defaultToSpeaker) — a mismatched re-assert after the unit starts
        // silently kills mic capture (24ab72b regression).
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
        return true
    }


    /// CallKit's didActivate on the WebRTC path: the call's audio session, then this stack's audio unit.
    static func activateAudioSession(_ session: AVAudioSession) {
        configureCallAudioSession(session)
        enableAudioUnit()
    }

    /// The call's AVAudioSession, the same for both call media stacks (`CallMediaClient`): category,
    /// options, speaker pick and route observation. Touches no WebRTC framework.
    static func configureCallAudioSession(_ session: AVAudioSession) {
        activeAudioSession = session
        isAudioSessionConfigured = true
        // Re-assert the FULL category (not just mode): CallKit hands us its own
        // audio session in didActivate and its defaults carry no options —
        // without these, the native call screen's speaker toggle has nothing
        // to override (no .defaultToSpeaker baseline) and Bluetooth HFP
        // headsets aren't offered as routes. .defaultToSpeaker is only the
        // BASELINE route: the native speaker button still toggles the
        // overrideOutputAudioPort on top of it, exactly like WhatsApp.
        // HISTORY: 24ab72b removed .defaultToSpeaker (echo fix attempt) — that
        // KILLED MIC CAPTURE entirely (server saw connected track, zero user
        // audio turns, "No audio frame received" x25 in 5 min on 2026-09-21
        // 20:30-20:35). Reverted; echo is now handled by the prompt ECHO GUARD.
        try? session.setCategory(.playAndRecord, mode: .voiceChat,
                                 options: [.allowBluetoothHFP, .defaultToSpeaker])
        try? session.setPreferredSampleRate(48000)
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
        // Restore the user's speaker pick across CallKit re-activations
        // (hold/unhold, interruption recovery) — defaults are per-call state.
        if let enabled = speakerEnabled {
            try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
        }
        startRouteObservation()
    }

    /// stasel's RTCAudioSession, WebRTC path only.
    static func enableAudioUnit() {
        // useManualAudio must be configured BEFORE the audio unit starts; with
        // manual audio the unit only starts on audioSessionDidActivate — which
        // can fire BEFORE connect() creates the track (fast-fulfill answer),
        // leaving the unit never started = ringing call with no audio at all.
        // Automatic mode lets WebRTC start the unit as soon as the session is
        // active and the track exists, whichever order they happen in.
        RTCAudioSession.sharedInstance().useManualAudio = false
        RTCAudioSession.sharedInstance().isAudioEnabled = true
    }

    static func deactivateAudioSession(_ session: AVAudioSession) {
        stopRouteObservation()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        activeAudioSession = nil
        isAudioSessionConfigured = false
    }

    /// True once CallKit's didActivate has configured the audio session for
    /// the CURRENT call (round-2 bug B: the push-answer path must not build
    /// the WebRTC audio unit against an unconfigured session — the category
    /// re-assert after the unit starts killed BOTH playout and capture).
    nonisolated(unsafe) static var isAudioSessionConfigured = false

    // MARK: Speaker routing (bug: speaker selection reverted to earpiece)

    /// The route the user picked for THIS call: true = speaker, false =
    /// receiver/earpiece. nil = no call active. Re-asserted on EVERY route
    /// change (Bluetooth connect/disconnect, headphones, CarPlay) — without
    /// this iOS silently falls back to the receiver after the change, which
    /// is exactly the "speaker toggles itself back" bug.
    nonisolated(unsafe) static var speakerEnabled: Bool?
    private nonisolated(unsafe) static var routeObserver: NSObjectProtocol?

    /// User tapped speaker on/off mid-call. Persists for the whole call via
    /// the route-change observer (NOT just a one-shot override).
    static func setSpeaker(_ on: Bool) {
        speakerEnabled = on
        guard let session = activeAudioSession else { return }
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
        // A category re-assert after the override can drop it; re-apply.
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
    }

    static func startRouteObservation() {
        guard routeObserver == nil else { return }
        // Static context: `self` is the metatype (not weakable); the observer
        // is removed explicitly in stopRouteObservation().
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { note in
            guard let enabled = Self.speakerEnabled,
                  let session = Self.activeAudioSession else { return }
            // Re-assert on EVERY change; the risky ones are newDeviceAvailable
            // (Bluetooth grabs the route) and oldDeviceUnavailable (headphones
            // yanked -> iOS picks the receiver, ignoring the override).
            if enabled {
                try? session.overrideOutputAudioPort(.speaker)
            }
        }
    }

    static func stopRouteObservation() {
        if let obs = routeObserver { NotificationCenter.default.removeObserver(obs) }
        routeObserver = nil
        speakerEnabled = nil
    }

    /// Full connect: build PC, create offer, POST to the gateway, set answer.
    static func connect(offerURL: String, tokenProvider: @escaping TokenProvider,
                        requestData: [String: Any] = [:]) async throws -> WebRTCClient {
        let client = WebRTCClient()
        client.baseURL = offerURL
        client.tokenProvider = tokenProvider

        RTCAudioSession.sharedInstance().useManualAudio = false
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        let config = RTCConfiguration()
        config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
        config.sdpSemantics = .unifiedPlan

        // Mic permission + session category BEFORE the offer — otherwise the
        // prompt can land mid-call or the session runs one-way.
        guard await ensureMicrophonePermission() else {
            throw CallError.microphoneDenied
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

        let pc = sharedFactory.peerConnection(with: config, constraints: constraints, delegate: client)
        client.pc = pc
        guard let pc else { throw CallError.sdp }

        // Audio: mic in, receiver out.
        let audioSource = sharedFactory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let track = sharedFactory.audioTrack(with: audioSource, trackId: "jarvis-audio")
        client.localAudioTrack = track
        pc.add(track, streamIds: ["jarvis-stream"])

        // Data channel MUST exist before the offer is generated: it negotiates
        // an m=application section into the SDP. Created after the handshake
        // (the old order) it never opens — gateway queued hello/transcripts
        // until overflow and the call was ring-only (no audio, no replies).
        client.openAppChannel()

        let offerConstraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"],
            optionalConstraints: nil)
        let offerSDPString: String = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            pc.offer(for: offerConstraints) { sdp, err in
                if let sdp {
                    // Resume with the SDP string (Sendable) — RTCSessionDescription
                    // is a non-Sendable ObjC class and can't cross a continuation.
                    cont.resume(returning: sdp.sdp)
                } else { cont.resume(throwing: err ?? CallError.sdp) }
            }
        }
        let offerSDP = RTCSessionDescription(type: .offer, sdp: offerSDPString)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offerSDP) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }

        // POST {sdp, type} → {sdp, type:"answer", pc_id}
        let token = try await tokenProvider()
        guard let offerURL = URL(string: offerURL) else { throw CallError.gateway("bad offer URL") }
        var req = URLRequest(url: offerURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 90   // gateway bootstraps the voice session (brain context+tools) inside the offer POST; 20-66s spikes seen in the wild — default 60s was too tight (voice-failure-diagnosis.md fault #3)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        var payload: [String: Any] = [
            "sdp": offerSDP.sdp,
            "type": "offer",
        ]
        if !requestData.isEmpty { payload["request_data"] = requestData }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CallError.gateway("offer HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        struct Answer: Decodable { let sdp: String; let type: String; let pc_id: String? }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        client.pcID = answer.pc_id
        let remote = RTCSessionDescription(type: .answer, sdp: answer.sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remote) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }

        // (The "app" data channel + pings were set up pre-offer — see connect().)
        return client
    }

    /// Suspends until ICE reaches connected/completed, or throws after
    /// `timeout` seconds. Polled at 100 ms — fine for one-shot call setup.
    func waitUntilConnected(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !connected {
            if Date() > deadline {
                throw CallError.gateway("no media connection within \(Int(timeout))s")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func openAppChannel() {
        let config = RTCDataChannelConfiguration()
        config.isOrdered = true
        guard let dc = pc?.dataChannel(forLabel: "app", configuration: config) else { return }
        dc.delegate = self
        appChannel = dc
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "jarvis.webrtc.ping"))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, let dc = self.appChannel, dc.readyState == .open else { return }
            // isBinary MUST stay false: the gateway's keepalive (pipecat
            // SmallWebRTCConnection) only counts TEXT frames that start with
            // "ping" — a binary ping misses the keepalive branch, throws in
            // its json.loads, and is error-logged every second while the
            // session's liveness clock never advances (voice_page.html and
            // probe_webrtc_native.py both send text; we must match).
            dc.sendData(RTCDataBuffer(data: Data("ping".utf8), isBinary: false))
        }
        timer.resume()
        pingTimer = timer
    }

    private func handleAppMessageJSON(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return }
        onAppMessage?(dict)
    }

    enum CallError: LocalizedError {
        case sdp
        case microphoneDenied
        case gateway(String)
        var errorDescription: String? {
            switch self {
            case .sdp: return "could not build WebRTC offer"
            case .microphoneDenied: return "microphone access denied — enable it in Settings to place calls"
            case .gateway(let why): return "gateway: \(why)"
            }
        }
    }

    /// Speak text through the live session (gateway /api/say).
    func say(_ text: String) async {
        guard let pcID else { return }
        _ = try? await post(path: "/api/say", body: ["pc_id": pcID, "text": text])
    }

    /// End the voice session (gateway /api/hangup) and tear down.
    func hangup() {
        pingTimer?.cancel()
        pingTimer = nil
        cancelDisconnectGrace()
        appChannel?.close()
        appChannel = nil
        if let pcID {
            Task { _ = try? await self.post(path: "/api/hangup", body: ["pc_id": pcID]) }
        }
        pc?.close()
        pc = nil
        connected = false
        statsTimer?.cancel()
        statsTimer = nil
        levelTimer?.cancel()
        levelTimer = nil
    }

    private func post(path: String, body: [String: Any]) async throws -> Data {
        let urlStr = baseURL.replacingOccurrences(of: "/api/offer", with: path)
        guard let url = URL(string: urlStr) else { throw CallError.gateway("bad URL: \(path)") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = try? await tokenProvider() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }

    // MARK: RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let wasConnected = connected
        connected = (newState == .connected || newState == .completed)
        if connected && !wasConnected && !connectedFired {
            connectedFired = true
            onConnected?()
        }
        switch newState {
        case .connected, .completed:
            // ICE recovered (blip ended) — stand the grace timer down.
            cancelDisconnectGrace()
        case .failed:
            cancelDisconnectGrace()
            onConnectionFailed?("media connection failed")
        case .closed:
            cancelDisconnectGrace()
            // Only terminal if we never got connected (a normal hangup closes
            // the PC deliberately and CallManager already handles that path).
            if !connected { onConnectionFailed?("media connection closed before connecting") }
            else {
                // Remote (server/JARVIS) hung up: peerLeft over the app channel
                // normally delivers this first; .closed is the belt-and-braces.
                DispatchQueue.main.async { self.onConnectionFailed?("remote ended the call") }
            }
        case .disconnected:
            // Transient while it lasts. If we NEVER connected it's terminal
            // immediately; if we had, allow a grace window — a Wi-Fi→cellular
            // handoff usually recovers within seconds. Expiry = dead line.
            if !connected {
                onConnectionFailed?("media connection lost before connecting")
            } else {
                startDisconnectGrace()
            }
        default:
            break
        }
    }

    // MARK: Mid-call drop detection

    private func startDisconnectGrace() {
        guard disconnectGrace == nil else { return } // already counting down
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(Self.disconnectGraceSeconds))
        t.setEventHandler { [weak self] in
            guard let self, self.connected == false, self.disconnectGrace != nil else { return }
            self.cancelDisconnectGrace()
            self.onConnectionFailed?("media connection lost (no recovery within \(Self.disconnectGraceSeconds)s)")
        }
        t.resume()
        disconnectGrace = t
    }

    private func cancelDisconnectGrace() {
        disconnectGrace?.cancel()
        disconnectGrace = nil
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        // ROUND-2 (bug B verification): the remote (JARVIS) audio track is
        // live. Log it — without this there is no app-side signal that the
        // downlink exists, which is how "gateway spoke, phone silent" passed
        // as verified before.
        if let track = transceiver.receiver.track, track.kind == "audio" {
            print("[WebRTCClient] remote audio track receiving (playout path armed)")
            startPlayoutWatchdog()
        }
    }

    // MARK: Playout watchdog (bug B verification signal)

    /// Polls the inbound-audio stats every 5s and logs packets/level so a
    /// "silent call" is diagnosable from the phone's own logs: gateway logs
    /// `audio summary ... out=N` (what it SENT); these lines prove what the
    /// phone RECEIVED (jitterBufferEmittedCount / concealedSamples). If the
    /// gateway sent >0 and the phone shows no packets, the loss is on the
    /// device/route side — no more guessing.
    private var statsTimer: DispatchSourceTimer?
    private func startPlayoutWatchdog() {
        guard statsTimer == nil, let pc else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: 5.0)
        t.setEventHandler { [weak self] in
            guard let self, let pc = self.pc else { return }
            pc.statistics { report in
                for stat in report.statistics.values {
                    guard let type = stat.values["type"] as? String,
                          type == "inbound-rtp",
                          (stat.values["kind"] as? String ?? stat.values["mediaType"] as? String) == "audio" else { continue }
                    let packets = stat.values["packetsReceived"].map { "\($0)" } ?? "?"
                    let emitted = stat.values["jitterBufferEmittedCount"].map { "\($0)" } ?? "?"
                    let concealed = stat.values["concealedSamples"].map { "\($0)" } ?? "?"
                    print("[WebRTCClient] playout stats: packetsReceived=\(packets) emitted=\(emitted) concealed=\(concealed)")
                }
            }
        }
        t.resume()
        statsTimer = t
        startLevelSampling()
    }

    /// JARVIS's voice level for the Aura field. `audioLevel` on the inbound audio stat is 0...1.
    private var levelTimer: DispatchSourceTimer?
    private func startLevelSampling() {
        guard levelTimer == nil, let pc else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self, let pc = self.pc else { return }
            pc.statistics { [weak self] report in
                var level: Float = 0
                for stat in report.statistics.values {
                    guard (stat.values["type"] as? String) == "inbound-rtp" else { continue }
                    let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
                    guard kind == "audio" else { continue }
                    if let number = stat.values["audioLevel"] as? NSNumber { level = number.floatValue }
                }
                self?.onRemoteAudioLevel?(min(1, max(0, level)))
            }
        }
        t.resume()
        levelTimer = t
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        // Required by RTCPeerConnectionDelegate (M130). The gateway client
        // creates its own "app" data channel in openAppChannel(); if the
        // peer opens one instead, adopt it so app messages still flow.
        dataChannel.delegate = self
        appChannel = dataChannel
    }

    // MARK: RTCDataChannelDelegate (the gateway's "app" channel)

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        // nothing to do; the ping timer checks readyState before each send
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        handleAppMessageJSON(buffer.data)
    }
}
