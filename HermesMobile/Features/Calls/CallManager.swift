import Combine
import Foundation
import PushKit
import CallKit
import AVFoundation
import UIKit

/// Ported from the JARVIS v1 app (branch `main`, proven on device): PushKit VoIP provider +
/// CallKit call controller. v3 differences: the Bearer comes from `JarvisVoiceAuth` (a native
/// token minted from the saved JARVIS sign-in) and the endpoints from `JarvisCallEndpoints`.
///
/// Lifecycle:
///  1. App launch -> `CredentialProviderFixture`/registration: `reportNewIncomingVoIPPush`
///     is only called when a push arrives; PushKit registration happens in `pushRegistry(_:didUpdate:)`.
///  2. Bridge fires a VoIP push with payload {reason, call_id, gateway_ws, scheduled_by}.
///  3. We MUST report the incoming call to CallKit before exiting this callback
///     (iOS kills the app otherwise), then connect WebRTC asynchronously.
@MainActor
final class CallManager: NSObject, ObservableObject {
    /// The live manager: its calls are placed through CallKit.
    static let shared = CallManager(requestingStartWith: nil)

    @Published var lastPayload: VoIPPayload?
    @Published var activeCallUUID: UUID?
    @Published var callState: String = "idle"
    /// Latest gateway state pushed over the app data channel ("hello",
    /// "state", "transcript", "metrics" messages) — surfaced on the Calls tab.
    @Published var sessionInfo: String = ""
    @Published var lastTranscript: String?
    /// How loud JARVIS is right now, 0...1, from the inbound WebRTC audio. The voice screen's
    /// Aura field breathes with it while JARVIS is speaking.
    @Published var remoteAudioLevel: Double = 0
    /// Current speaker pick (mirrors WebRTCClient.speakerEnabled) so the UI
    /// toggle reflects route-change re-assertions too.
    @Published var isSpeakerOn: Bool = false

    private var callController: CXCallController?
    private var provider: CXProvider?
    /// The live call's media: `WebRTCClient` or `LiveKitCallClient`, whichever this launch uses
    /// (`JarvisCallMediaFlag`).
    private var media: (any CallMediaClient)?
    /// CallKit activated the call's audio (didActivate) and has not taken it back. The LiveKit
    /// path's 3 s start deadline reads it.
    private var isCallAudioActive = false
    /// The "Unlock once, sir." line of a call answered before the first unlock, while it plays.
    private var localLine: JarvisLocalLine?
    /// lastPayload of the call currently being answered (read before WebRTC connect)
    private(set) var pendingAnswerPayload: VoIPPayload?
    /// The chat of the last call placed (nil after a push), so the voice screen's redial stays in it.
    private(set) var redialChat: CallChatLink?
    /// Call-log bookkeeping for the live call (entry id + wall-clock start).
    private var logEntryID: String?
    private var callStart: Date?
    /// Native call screen mute/hold state for the LIVE call (toggled from the
    /// CallKit UI). Kept here (not only on the WebRTCClient) so it survives
    /// client re-creation, is re-applied to the fresh mic track at connect
    /// time, and is reset per call — a muted previous call must never start
    /// the next one muted.
    @Published private(set) var isCallMuted = false
    private var isCallHeld = false
    /// call_id -> end time for calls that JUST finished. APNs re-delivers
    /// pushes (at-least-once) and those retries can arrive AFTER the call was
    /// answered/ended — the active-call dedupe guard no longer matches then
    /// (activeCallUUID is nil) and the phone RANG AGAIN for a dead call.
    /// A call_id seen here within the window is acknowledged + ended without
    /// ringing (no second log entry either — the original entry exists).
    private var recentlyEndedCallIDs: [String: Date] = [:]
    private static let redeliveryWindow: TimeInterval = 10 * 60

    /// "Call me" button: the outgoing log entry was already written by the
    /// Calls tab — adopt it so endActiveCall stamps its outcome/duration.
    func trackOutgoingLog(entryID: String) {
        logEntryID = entryID
        callStart = Date()
    }

    /// Speaker on/off for the active call. The override is re-asserted by
    /// WebRTCClient's route-change observer, so the pick holds for the whole
    /// call (Bluetooth/headphone events can't silently revert it).
    func setSpeaker(_ on: Bool) {
        isSpeakerOn = on
        WebRTCClient.setSpeaker(on)
    }

    /// The voice screen's mute button: the same state the native call screen's mute drives.
    var isMuted: Bool { isCallMuted }

    func toggleMuteFromInChat() {
        isCallMuted.toggle()
        media?.setMuted(isCallMuted)
        if let uuid = activeCallUUID {
            callController?.request(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: isCallMuted))) { _ in }
        }
    }

    // MARK: The Watch's hand on the live call

    /// The push's `call_id` while a push-originated call is up, so the Watch can tell its own
    /// call from another. A direct call has none: the Watch never saw it. The payload is set a
    /// few lines before the call is, and it is cleared a few lines before the phone says the call
    /// is over, so "up" is the CallKit call, not the payload.
    var watchCallID: String? {
        guard let payload = pendingAnswerPayload, payload.scheduledBy != "ios-app-direct",
              activeCallUUID != nil else { return nil }
        return payload.callID
    }

    /// The push call that ended last. The mirror still names it once the phone says the call is
    /// over: the Watch may still be ringing that id, and acts only on a mirror of the call it
    /// holds, so a stale "idle" cannot drop a fresh ring.
    private var lastEndedPushCallID: String?

    /// What the mirror calls the phone's call: the live push call, or the one that just ended.
    /// `state` is the state being reported, not the stored one: `@Published` emits before the
    /// value is set, so when `watchCallUpdates` reports `idle` the stored state is still the
    /// call's, and a mirror read from it would name no call for a Watch still ringing it.
    private func mirrorCallID(state: String) -> String? {
        if let live = watchCallID { return live }
        return state == "idle" || state.hasPrefix("failed") ? lastEndedPushCallID : nil
    }

    /// The call as the Watch mirrors it (`PhoneWatchLink`).
    var watchCallState: WatchCallState {
        WatchCallState(callID: mirrorCallID(state: callState), state: callState, muted: isCallMuted, transcript: lastTranscript)
    }

    /// That, each time the state, the transcript or the mute changes. It starts with the call as
    /// it is now. The audio level is left out, so the Watch hears nothing per frame.
    var watchCallUpdates: AnyPublisher<WatchCallState, Never> {
        Publishers.CombineLatest3($callState, $lastTranscript, $isCallMuted)
            .map { [weak self] state, transcript, muted in
                WatchCallState(callID: self?.mirrorCallID(state: state), state: state, muted: muted, transcript: transcript)
            }
            .eraseToAnyPublisher()
    }

    /// The Watch's answer to the call `callID` names: CallKit takes the same answer action the
    /// phone's own screen drives, so the media path is unchanged, and the speaker comes on
    /// because the iPhone is now the call's speaker.
    func answerFromWatch(callID: String) {
        guard let uuid = activeCallUUID, watchCallID == callID, callState == "ringing" else { return }
        isWatchAnswered = true
        let taken: @Sendable (Error?) -> Void = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error { self.handleConnectionFailure(error.localizedDescription); return }
                self.setSpeaker(true)
            }
        }
        if let answeringWith {
            answeringWith(uuid, taken)
        } else {
            callController?.request(CXTransaction(action: CXAnswerCallAction(call: uuid)), completion: taken)
        }
    }

    /// The Watch hung up, or declined while ringing: the phone's call ends the same way.
    func endFromWatch(callID: String) {
        guard watchCallID == callID else { return }
        endActiveCall()
    }

    /// The Watch's mute button: the same state the phone's screens drive.
    func setMutedFromWatch(callID: String, muted: Bool) {
        guard watchCallID == callID, muted != isCallMuted else { return }
        toggleMuteFromInChat()
    }

    /// Tells the bridge a push-originated call is over, so it stops the Watch ringing with a
    /// silent push (`POST /bridge/call/ended`): when the phone answers or declines, and when a
    /// call ends. A Watch-answered call waits for its end, or the push would hang up the Watch's
    /// own call screen. A direct call is not the bridge's to end.
    private func tellBridgeCallEnded() {
        guard let callID = watchCallID else { return }
        if let bridgeNotice { bridgeNotice(callID); return }
        Task { _ = try? await JarvisCallEndpoints.bridgeRequest("call/ended", method: "POST", body: ["call_id": callID]) }
    }

    struct VoIPPayload {
        let reason: String
        let callID: String
        let gatewayWS: String
        let scheduledBy: String?
        /// The chat a direct call was started from; a push never carries one.
        var chat: CallChatLink? = nil
    }

    /// What an outgoing call asks CallKit: the call to start, and whether CallKit took it.
    typealias StartRequest = (_ call: UUID, _ completion: @escaping @Sendable (Error?) -> Void) -> Void
    /// The same for the Watch's answer to a ringing call.
    typealias AnswerRequest = StartRequest

    /// `startRequest` answers an outgoing call's start request in place of CallKit, so
    /// `placeDirectCall` runs in a test without a provider or a call; `answeringWith` does the
    /// same for a Watch answer, and `notifyingBridgeOfEnd` hears the `call_id` instead of the
    /// bridge. Any of the three also keeps `handleVoIPPayload` from making a provider.
    init(requestingStartWith startRequest: StartRequest?, answeringWith: AnswerRequest? = nil,
         notifyingBridgeOfEnd: ((String) -> Void)? = nil) {
        self.startRequest = startRequest
        self.answeringWith = answeringWith
        self.bridgeNotice = notifyingBridgeOfEnd
        super.init()
    }

    private let startRequest: StartRequest?
    private let answeringWith: AnswerRequest?
    private let bridgeNotice: ((String) -> Void)?
    private var isDrivenByTest: Bool { startRequest != nil || answeringWith != nil }
    /// The Watch answered the live call. Its call screen follows the phone's then, and the
    /// bridge is told the call ended only when it really does, not at the answer.
    private var isWatchAnswered = false

    // MARK: PushKit registration

    func registerVoIP() {
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        voipRegistry = registry
    }
    private var voipRegistry: PKPushRegistry?

    /// Last PushKit token seen, persisted so registration can be RE-KICKED
    /// after the launch-time retry loop has burned out (see
    /// retryDeviceRegistration — the fresh-install day-one seam).
    ///
    /// `nonisolated` is REQUIRED: the PushKit delegate
    /// (pushRegistry(_:didUpdate:for:) below) is `nonisolated` — the system
    /// calls it on its own queue — and a plain `static let` in a @MainActor
    /// class is MainActor-isolated, so reading `Self.tokenKey` there is a
    /// hard compile error ("main actor-isolated static property 'tokenKey'
    /// can not be referenced from a nonisolated context", build 2 / run
    /// 35420950536). An immutable `String` constant of Sendable type may be
    /// nonisolated — every call site (MainActor and PushKit queue) reads the
    /// same value. UserDefaults itself is thread-safe.
    private nonisolated static let tokenKey = "jarvis.push.voiptoken"
    /// The Watch's own PushKit token, as it last reported it over WatchConnectivity. It goes to
    /// the bridge with the phone's, so the bridge rings both.
    private nonisolated static let watchTokenKey = "jarvis.push.watchtoken"

    /// `POST /bridge/register`'s body: the phone's token, its bundle, and the Watch's token
    /// when the phone has one. An empty Watch token clears the bridge's.
    static func registrationBody(deviceToken: String, watchToken: String?, bundleID: String) -> [String: Any] {
        var body: [String: Any] = ["device_token": deviceToken, "bundle_id": bundleID]
        if let watchToken { body["watch_token"] = watchToken }
        return body
    }

    /// The Watch reported its PushKit token (or, empty, that it lost it): remembered now, and
    /// registered with the next attempt, which starts at once when the phone's own token is in.
    func registerWatchToken(_ token: String) {
        guard token != UserDefaults.standard.string(forKey: Self.watchTokenKey) else { return }
        UserDefaults.standard.set(token, forKey: Self.watchTokenKey)
        guard let phone = UserDefaults.standard.string(forKey: Self.tokenKey), !phone.isEmpty else { return }
        Task { await sendDeviceToken(phone) }
    }

    /// Re-attempt /register using the STORED PushKit token. Called when
    /// isAuthed flips true (password login OR manual token in Settings).
    ///
    /// Why this exists: on a fresh install the PushKit token arrives at
    /// launch — while the user is still on Setup/Login, BEFORE any Bearer
    /// exists — so the launch-time retry loop (5 attempts, ~30s) exhausts
    /// unauthenticated and gives up. The user then spends minutes on the
    /// login round trip; without this re-kick the bridge never learns the
    /// token until the NEXT cold launch, `device_registered` stays false,
    /// and "ring this phone" is dead on day one even though the user did
    /// everything right. Each attempt re-reads the CURRENT access token, so
    /// this call lands the registration the moment auth exists.
    func retryDeviceRegistration() async {
        guard let token = UserDefaults.standard.string(forKey: Self.tokenKey),
              !token.isEmpty else { return }
        await sendDeviceToken(token)
    }

    // MARK: Incoming push (called from AppDelegate)

    func handleVoIPPayload(_ payload: [AnyHashable: Any], onReported: (() -> Void)? = nil) {
        let p = VoIPPayload(
            reason: payload["reason"] as? String ?? "JARVIS call",
            callID: payload["call_id"] as? String ?? UUID().uuidString.prefix(8).description,
            gatewayWS: payload["gateway_ws"] as? String ?? "/voice-gw",
            scheduledBy: payload["scheduled_by"] as? String
        )
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "JARVIS")
        update.hasVideo = false
        update.localizedCallerName = "JARVIS"
        // Native screen parity: show the hold button (Siri/cellular-call
        // interruptions use it) alongside the always-present mute/speaker.
        update.supportsHolding = true

        lastPayload = p
        redialChat = nil
        refreshProviderConfigurationForLiveKit()
        // Post-end redelivery guard: a push for a call that JUST ended (in any
        // direction) must not ring the phone again — whether we're idle OR in
        // the middle of another call. Apple still requires every VoIP push to
        // reach CallKit, so report + immediately end; nothing is logged (the
        // original entry exists and already has its outcome).
        recentlyEndedCallIDs = recentlyEndedCallIDs.filter {
            Date().timeIntervalSince($0.value) < Self.redeliveryWindow
        }
        if recentlyEndedCallIDs[p.callID] != nil {
            let dedupeID = UUID()
            provider?.reportNewIncomingCall(with: dedupeID, update: update) { [weak self] _ in
                self?.provider?.reportCall(with: dedupeID, endedAt: Date(), reason: .remoteEnded)
                onReported?()
            }
            return
        }
        // Re-delivery guard: APNs is at-least-once and the bridge retries, so
        // the SAME call_id can wake us while that call is already ringing or
        // active. Reporting it again under a NEW uuid stacks a second CallKit
        // call on top of the live one and (worse) overwrites logEntryID, so
        // the real entry never gets its outcome stamp.
        if let existing = activeCallUUID, pendingAnswerPayload?.callID == p.callID {
            // Same call re-delivered: re-report with the SAME uuid (CallKit
            // treats it as a duplicate for an existing call) so the report
            // handler still runs and PushKit's completion resolves — Apple
            // requires every VoIP push to reach CallKit.
            provider?.reportNewIncomingCall(with: existing, update: update) { [weak self] error in
                if let error { print("[CallManager] duplicate report rejected: \(error)") }
                onReported?()
            }
            return
        }
        if activeCallUUID != nil {
            // A DIFFERENT call while one is live: one call at a time —
            // acknowledge the report (Apple contract) and end it immediately;
            // the user's live call stays untouched. Logged as missed.
            let bumpedID = UUID()
            let bumpUpdate = update
            let bumpReason = p.reason
            provider?.reportNewIncomingCall(with: bumpedID, update: bumpUpdate) { [weak self] _ in
                self?.provider?.reportCall(with: bumpedID, endedAt: Date(), reason: .remoteEnded)
                onReported?()
            }
            let bumpEntry = CallLogStore.shared.add(reason: bumpReason, outgoing: false)
            CallLogStore.shared.finish(id: bumpEntry, outcome: "missed")
            // Remember THIS push's call_id too: the bridge re-delivers VoIP
            // pushes (at-least-once), so without this every retry of the
            // bumped call rings/logs ANOTHER phantom "missed" entry while the
            // live call continues (one per retry, 10-min window).
            recentlyEndedCallIDs[p.callID] = Date()
            return
        }
        pendingAnswerPayload = p
        // Reset per-call native-screen state: mute/hold flags left on by the
        // previous call must not bleed into this one (they are re-applied to
        // the fresh WebRTCClient's mic track at connect time).
        isCallMuted = false
        isCallHeld = false
        isCallAudioActive = false
        isWatchAnswered = false
        // Persistent log: record the incoming call even if it's never answered
        // (PushKit may wake us while killed; this is the only trace it happened).
        // Outcome is stamped later: "answered" on connect, "missed" on decline.
        logEntryID = CallLogStore.shared.add(reason: p.reason, outgoing: false)

        let uuid = UUID()
        activeCallUUID = uuid
        // A test's seams answer the report themselves, with no provider or call (as a direct
        // call's start does).
        if !isDrivenByTest { setupCallUI() }
        callState = "ringing"
        // Report BEFORE returning from the VoIP push callback (hard requirement).
        // The PushKit completion fires only when CallKit ACCEPTS the report —
        // resolving it earlier is the classic crash-and-wedge (killed-app wake).
        provider?.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            if let error { print("[CallManager] report incoming failed: \(error)") }
            onReported?()
        }
    }

    // MARK: Outgoing call ("Talk to JARVIS" — app-initiated, no APNs needed)

    /// Places a DIRECT call from the app: we drive CallKit's start-call
    /// action ourselves and dial the voice gateway immediately (no VoIP
    /// push involved). This is the path that works before the APNs p8 is
    /// installed, and it reuses the exact same WebRTC connect as answering.
    /// While a call is already live it asks CallKit for nothing: one call at a time.
    /// `chat` is the chat whose voice button started the call; nil from anywhere else.
    func placeDirectCall(chat: CallChatLink? = nil) async {
        guard activeCallUUID == nil else { return } // one call at a time
        let uuid = UUID()
        activeCallUUID = uuid
        redialChat = chat
        // NO reason on direct outgoing calls: the gateway reserves a
        // non-empty request_data.reason for JARVIS-INITIATED calls (VoIP
        // push bridge /call). A direct call that carried a reason got the
        // "(Automatic notice: this is a JARVIS-initiated call…)" prompt +
        // end_call instruction injected server-side — the call announced
        // itself as automated and hung up (the exact bug Enrique reported).
        pendingAnswerPayload = VoIPPayload(
            reason: "",
            callID: uuid.uuidString.prefix(8).description,
            gatewayWS: "/voice-gw",
            scheduledBy: "ios-app-direct",
            chat: chat)
        logEntryID = CallLogStore.shared.add(reason: "JARVIS call (from iOS app)", outgoing: true)
        isCallAudioActive = false
        isWatchAnswered = false
        // CallKit's start needs the provider; a test's request (below) answers itself, with no call.
        if startRequest == nil {
            setupCallUI()
            refreshProviderConfigurationForLiveKit()
        }
        callState = "dialing"
        let handle = CXHandle(type: .generic, value: "JARVIS")
        let start = CXStartCallAction(call: uuid, handle: handle)
        start.isVideo = false
        let answered: @Sendable (Error?) -> Void = { [weak self] error in
            Task { @MainActor in
                if let error {
                    self?.handleConnectionFailure(error.localizedDescription)
                }
                // On success we wait for perform(_:CXStartCallAction) — the
                // actual WebRTC dial happens there (CallKit contract).
            }
        }
        if let startRequest {
            startRequest(uuid, answered)
        } else {
            callController?.request(CXTransaction(action: start), completion: answered)
        }
    }

    /// Shared CallKit UI setup (provider + controller) for both directions.
    private func setupCallUI() {
        guard provider == nil else { return }
        let prov = CXProvider(configuration: Self.providerConfiguration())
        // Xcode 26 SDK: CXProvider.delegate became ObjC-direct and is no
        // longer visible to Swift — setDelegate(_:queue:) is the exposed API.
        prov.setDelegate(self, queue: nil)
        provider = prov
        callController = CXCallController()
    }

    private static func providerConfiguration() -> CXProviderConfiguration {
        let config = CXProviderConfiguration(localizedName: "JARVIS")
        config.supportsVideo = false
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.supportedHandleTypes = [.generic]
        // WhatsApp behavior: ending a JARVIS call should NOT populate the
        // Phone app's Recents list with fake "cellular" entries.
        config.includesCallsInRecents = false
        return config
    }

    /// LiveKit path (design 4.7): the provider's configuration is set again before every report or
    /// start, against an iOS 27 report of didActivate never firing. The WebRTC path keeps its order.
    private func refreshProviderConfigurationForLiveKit() {
        guard JarvisCallMediaFlag.current?.media == .livekit, let provider else { return }
        provider.configuration = Self.providerConfiguration()
    }

    // MARK: Answer / end (driven by CXProviderDelegate)

    private func connectWebRTC() async throws {
        guard let payload = pendingAnswerPayload else { return }
        callState = "connecting"
        callStart = Date()
        let base = JarvisCallEndpoints.voiceGateway.absoluteString
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let offerURL = base + payload.gatewayWS + "/api/offer"
        let client = try await WebRTCClient.connect(offerURL: offerURL,
                                                    tokenProvider: { @Sendable in try await JarvisVoiceAuth.shared.validAccessToken() },
                                                    requestData: payload.reason.isEmpty
                                                        ? ["surface": "ios"]           // conversational (outgoing)
                                                        : ["surface": "ios", "reason": payload.reason])
        // Gateway app messages ride the WebRTC data channel (same as the CC
        // voice page): hello carries brain/tts/stt, "state" drives the call
        // state label, transcripts show what JARVIS said.
        // The callback fires on the WebRTC queue with a non-Sendable [String:
        // Any] dict; re-box it as @Sendable before the MainActor hop.
        client.onAppMessage = { [weak self] msg in
            let sendableMsg = msg as NSDictionary as? [String: Any] ?? msg
            nonisolated(unsafe) let boxedMsg = sendableMsg
            Task { @MainActor in self?.handleAppMessage(boxedMsg) }
        }
        // Terminal ICE failure (never reached connected): fail the call state,
        // stamp the log, and drop the CallKit call instead of hanging.
        client.onConnectionFailed = { [weak self] why in
            nonisolated(unsafe) let boxedWhy = why
            Task { @MainActor in self?.handleConnectionFailure(boxedWhy) }
        }
        client.onRemoteAudioLevel = { [weak self] level in
            let value = Double(level)
            Task { @MainActor in self?.remoteAudioLevel = value }
        }
        media = client
        // Re-apply the live call's native-screen mute/hold to this fresh
        // client's mic track (state can flip while media is still connecting).
        client.setMuted(isCallMuted)
        client.setHeld(isCallHeld)
        // Connect deadline: the call is only "active" once media actually
        // flows. If ICE never connects (dead gateway, NAT mismatch, network
        // drop), this throws after 15s and the caller's catch path fails the
        // call — no more "answered" log entries for calls that never rang.
        do {
            try await client.waitUntilConnected(timeout: 15)
        } catch {
            client.hangup()
            media = nil
            remoteAudioLevel = 0
            throw error
        }
        callState = "active"
        CallLogStore.shared.finish(id: logEntryID, outcome: "answered")
        CallHaptics.success()
    }

    /// ICE reached a terminal failed/closed/disconnected state without ever
    /// connecting: surface the failure, stamp the log, tear the call down.
    private func handleConnectionFailure(_ why: String, outcome: String = "failed") {
        guard activeCallUUID != nil else { return } // already ended/hangup path
        guard !callState.hasPrefix("failed") else { return }
        tellBridgeCallEnded()
        callState = "failed: \(why)"
        JarvisClientLog.record("call", "call failed: \(why)")
        CallLogStore.shared.finish(id: logEntryID, outcome: outcome)
        logEntryID = nil
        callStart = nil
        CallHaptics.error()
        if let uuid = activeCallUUID { provider?.reportCall(with: uuid, endedAt: Date(), reason: .failed) }
        media?.hangup()
        media = nil
        localLine = nil
        remoteAudioLevel = 0
        // Same post-end redelivery memory for the failure path.
        if let p = pendingAnswerPayload {
            recentlyEndedCallIDs[p.callID] = Date()
            lastEndedPushCallID = p.callID
        }
        pendingAnswerPayload = nil
        activeCallUUID = nil
        sessionInfo = ""
        lastTranscript = nil
    }

    private func handleAppMessage(_ msg: [String: Any]) {
        // Pipecat signalling envelope: {"type":"signalling","message":{...}}.
        // "peerLeft" = the server (JARVIS) hung up — end the CallKit call.
        if msg["type"] as? String == "signalling",
           let inner = msg["message"] as? [String: Any],
           inner["type"] as? String == "peerLeft" {
            Task { @MainActor in self.endActiveCall() }
            return
        }
        switch msg["type"] as? String {
        case "hello":
            let brain = (msg["brain"] as? String ?? "").split(separator: ":").last.map(String.init) ?? ""
            sessionInfo = brain.isEmpty ? "connected" : "connected · \(brain)"
        case "state":
            let st = msg["state"] as? String ?? ""
            let label = msg["label"] as? String
            if st == "error" {
                // Gateway pipeline died mid-call (session.py now pushes this
                // on a crash). Fail the call properly: CallKit ended + log
                // stamp + teardown — never leave the phone on a dead line.
                handleConnectionFailure(label ?? "gateway session error")
            }
            else if st == "speaking" { callState = "active · speaking" }
            else if st == "working" { callState = label.map { "active · \($0)" } ?? "active · working" }
            else { sessionInfo = label ?? st }
        case "transcript":
            if msg["role"] as? String == "assistant", let text = msg["text"] as? String {
                lastTranscript = text
            }
        case "audio_summary":
            // Gateway session-stop audio verification (build 68 forensics)
            // relayed at the END of the call, just before peerLeft. Stamp the
            // still-open log entry so the call history can show a REAL
            // "audio in/out confirmed" line — never fabricated when absent.
            // Numbers arrive as NSNumber; intValue tolerates both Int and
            // Double JSON encodings.
            let inF = (msg["audio_in_frames"] as? NSNumber)?.intValue
                ?? Int(msg["audio_in_frames"] as? Double ?? -1)
            let outF = (msg["audio_out_frames"] as? NSNumber)?.intValue
                ?? Int(msg["audio_out_frames"] as? Double ?? -1)
            if inF >= 0, outF >= 0 {
                CallLogStore.shared.stampAudioSummary(id: logEntryID,
                                                      inFrames: inF, outFrames: outF)
            }
        default:
            break
        }
    }

    func endActiveCall() {
        // Stamp the log with outcome + duration before tearing down.
        if callState.hasPrefix("failed") {
            // handleConnectionFailure ALREADY stamped this entry "failed" and
            // cleared logEntryID. Stamping again with id:nil hits CallLogStore's
            // "latest open entry" fallback — which, if a new call started after
            // the failure (or one is ringing now), mis-stamps THAT entry as
            // "failed". Only stamp when we still own the entry.
            if let id = logEntryID { CallLogStore.shared.finish(id: id, outcome: "failed") }
        } else if let start = callStart, callState == "active" || callState.hasPrefix("active") {
            CallLogStore.shared.finish(id: logEntryID, outcome: "ended",
                                       durationSeconds: max(0, Int(Date().timeIntervalSince(start))))
        } else if callState == "ringing" || callState == "connecting" || callState == "dialing" {
            // Never picked up (declined in CallKit, or push woke us and the
            // user let it ring out).
            CallLogStore.shared.finish(id: logEntryID, outcome: "missed")
        }
        tellBridgeCallEnded()
        logEntryID = nil
        callStart = nil
        if let uuid = activeCallUUID { provider?.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded) }
        media?.hangup()
        media = nil
        localLine = nil
        remoteAudioLevel = 0
        // Remember this call_id so a late APNs re-delivery can't ring again.
        if let p = pendingAnswerPayload {
            recentlyEndedCallIDs[p.callID] = Date()
            lastEndedPushCallID = p.callID
        }
        pendingAnswerPayload = nil
        activeCallUUID = nil
        callState = "idle"
        sessionInfo = ""
        lastTranscript = nil
    }
}

// MARK: - PushKit

extension CallManager: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        let token = credentials.token.map { String(format: "%02x", $0) }.joined()
        guard !token.isEmpty else { return }
        // Persist BEFORE registering: retryDeviceRegistration() re-kicks from
        // this stored copy when auth flips later in the session (rotation —
        // PushKit reissuing a token — just overwrites it and re-registers).
        UserDefaults.standard.set(token, forKey: Self.tokenKey)
        Task { await self.sendDeviceToken(token) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }
        // PushKit's completion is a plain callback the system waits on from
        // its own queue; capturing it (invoked exactly once, inside CallKit's
        // report handler) is safe, but Swift 6.2's region check can't prove
        // it — bind before the MainActor hop (same pattern as the CXActions).
        nonisolated(unsafe) let reportCompletion = completion
        nonisolated(unsafe) let pushPayload = payload
        Task { @MainActor in
            // completion() is deferred until CallKit accepts the incoming-call
            // report (reportNewIncomingCall's own handler) — the Apple-required
            // ordering that keeps killed/locked wakeups from being wedged out.
            self.handleVoIPPayload(pushPayload.dictionaryPayload, onReported: reportCompletion)
        }
    }

    @MainActor
    private func sendDeviceToken(_ token: String) async {
        // /register accepts dual auth: the app sends its dashboard Bearer
        // (bridge-verified locally, same ladder as /call); agents use the
        // x-bridge-sig HMAC path.
        //
        // Registration RETRY: on a fresh install the PushKit token arrives at
        // launch — BEFORE the user has signed in — so the first attempt has
        // no Bearer and the bridge 401s it. Without a retry the bridge never
        // learns the token until the next cold launch and "ring this phone"
        // is dead on day one. Retry on an exponential backoff while the app
        // lives; each attempt re-reads the token so it upgrades itself to
        // authed the moment login completes.
        // Each attempt asks JarvisVoiceAuth for a valid Bearer (refreshing or minting it from the
        // saved JARVIS sign-in), so a launch before sign-in upgrades itself the moment one exists.
        let url = JarvisCallEndpoints.bridge.appendingPathComponent("register")
        for attempt in 0..<5 {
            var req = URLRequest(postTo: url)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: Self.registrationBody(
                deviceToken: token, watchToken: UserDefaults.standard.string(forKey: Self.watchTokenKey),
                bundleID: Bundle.main.bundleIdentifier ?? ""))
            if let tok = try? await JarvisVoiceAuth.shared.validAccessToken() {
                req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            }
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                return // registered — the bridge now knows this device
            }
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 2_000_000_000) // 2,4,8,16s
            }
        }
        // Exhausted (server down for the session): the next launch's
        // didUpdate credentials callback re-registers.
        JarvisClientLog.record("push", "VoIP device registration failed after 5 attempts", path: "/bridge/register")
    }
}

// MARK: - CallKit

extension CallManager: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in self.endActiveCall() }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        // CXAction is internally synchronized and CallKit permits fulfilling
        // from any thread; the MainActor hop is only for CallManager's
        // published state. Bind the non-Sendable action once so Swift 6.2's
        // region check doesn't flag the capture (same as CXEndCallAction).
        nonisolated(unsafe) let answerAction = action
        // Fulfill IMMEDIATELY: the answer action must not wait on the WebRTC
        // handshake (the offer POST alone has 20-66s spikes). A late fulfill
        // times out system-side on the lock screen — "can't answer unless the
        // app is open" — while a fast fulfill + async connect is the pattern
        // Apple expects (media config continues after didActivate).
        answerAction.fulfill()
        // ROUND-2 FIX (bug B, silent push-answer calls): on THIS path
        // CallKit fires didActivate (audio-session activation) while
        // connectWebRTC() is still inside its offer POST. On the OUTGOING
        // path connectWebRTC() completes BEFORE didActivate (it's awaited
        // ahead of reportOutgoingCall), so the WebRTC audio unit always
        // starts against an already-configured session. On the answer path
        // the unit was already running when didActivate re-asserted the
        // category — the exact 24ab72b mic-kill failure class, but hitting
        // BOTH directions this time (dead playout + dead capture; gateway
        // saw connected track, spoke 930ms/597ms turns, then "Media stream
        // error while reading the audio" when the phone stopped sending RTP
        // seconds in). Gate the connect on didActivate: wait until the
        // session is configured (bounded), then dial.
        // Bounded wait: didActivate normally lands within ~50-300ms of
        // fulfill on the answer path. 10s ceiling = fails the call rather
        // than a silent black hole if CallKit never activates. The wait
        // lives INSIDE the Task: this provider callback is a sync
        // nonisolated func (cannot await), and blocking it would only
        // delay CallKit — fulfill() already happened above.
        Task { @MainActor in
            // The Watch is ringing too. A Watch answer keeps its call screen; any other answer
            // stops the ringing.
            if !isWatchAnswered { tellBridgeCallEnded() }
            if await JarvisCallMediaFlag.resolve().media == .livekit {
                await self.answerLiveKit()
                return
            }
            if !WebRTCClient.isAudioSessionConfigured {
                print("[CallManager] answer path: waiting for didActivate before connect")
                let deadline = Date().addingTimeInterval(10)
                while !WebRTCClient.isAudioSessionConfigured && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            do {
                try await self.connectWebRTC()
            } catch {
                // Full teardown (CallKit ended + log + PC hangup + state
                // clear). Without clearing activeCallUUID the one-call-at-
                // a-time guard would block every future call attempt.
                self.handleConnectionFailure(error.localizedDescription)
            }
        }
    }

    /// Outgoing call: CallKit asks us to dial. Same WebRTC connect as
    /// answering an incoming push, driven by placeDirectCall().
    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        // Bind the non-Sendable action once (same rationale as CXAnswerCallAction).
        nonisolated(unsafe) let startAction = action
        nonisolated(unsafe) let startProvider = provider
        Task { @MainActor in
            if await JarvisCallMediaFlag.resolve().media == .livekit {
                self.startLiveKit(startAction, provider: startProvider)
                return
            }
            do {
                // CallKit contract: report outgoing-connected AT REAL CONNECT
                // TIME. Reporting Date() here (before media exists) started the
                // native call timer during dialing — the screen said "connected"
                // while ICE was still negotiating. reportOutgoingCall is also
                // what makes iOS show the full-screen native UI; the actual
                // WebRTC dial happens right after (CallKit contract).
                try await self.connectWebRTC()
                startProvider.reportOutgoingCall(with: startAction.callUUID, connectedAt: Date())
                startAction.fulfill()
            } catch {
                startAction.fail()
                // Full teardown — same as the answer-fail path (09:02) and
                // ICE failures: without the reportCall(endedAt:) here the
                // failed dial lingered in CallKit/system UI, and without
                // clearing pendingAnswerPayload the next incoming push could
                // be misread as a re-delivery of this dead call.
                self.handleConnectionFailure(error.localizedDescription)
                self.pendingAnswerPayload = nil
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        // CXAction is internally synchronized and CallKit permits fulfilling
        // from any thread; the MainActor hop is only for CallManager's
        // published state. Swift 6.2's region check can't see that the
        // non-Sendable action never escapes back into the caller's region,
        // so bind it once here.
        nonisolated(unsafe) let endAction = action
        Task { @MainActor in
            self.endActiveCall()
            endAction.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        // Native call screen's mute button (WhatsApp parity). Bind the
        // non-Sendable action once for the MainActor hop (house pattern).
        nonisolated(unsafe) let muteAction = action
        let muted = action.isMuted
        Task { @MainActor in
            self.isCallMuted = muted
            self.media?.setMuted(muted)
            muteAction.fulfill()
        }
    }

    /// Hold/unhold from the native call screen (or a second incoming call).
    /// CallKit deactivates/reactivates the audio session around this itself
    /// (each transition passes through didDeactivate/didActivate); we only
    /// gate the mic track here.
    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        nonisolated(unsafe) let heldAction = action
        let onHold = action.isOnHold
        Task { @MainActor in
            self.isCallHeld = onHold
            self.media?.setHeld(onHold)
            heldAction.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
        // One call at a time (maximumCallGroups = 1) means CallKit never
        // dispatches this in practice; acknowledge unconditionally so a
        // future multi-call scenario can't wedge the provider.
        nonisolated(unsafe) let groupAction = action
        Task { @MainActor in
            groupAction.fulfill()
        }
    }

    /// DTMF from the native keypad (iOS shows one for generic handles).
    /// JARVIS is not a PBX — acknowledge so the action doesn't time out.
    nonisolated func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        nonisolated(unsafe) let dtmfAction = action
        Task { @MainActor in
            dtmfAction.fulfill()
        }
    }

    // MARK: Audio interruptions / action timeouts

    /// If any CallKit action stalls (e.g. the audio session was yanked by an
    /// interruption — Siri, cellular call, alarm — and the answer/start action
    /// never completed), iOS calls this after its timeout. Fail the action so
    /// CallKit's state machine unblocks instead of wedging the provider.
    nonisolated func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        nonisolated(unsafe) let timedOutAction = action
        Task { @MainActor in
            print("[CallManager] CXAction timed out: \(type(of: timedOutAction))")
            timedOutAction.fail()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // AVAudioSession is non-Sendable; bind for the Task hop (house pattern).
        nonisolated(unsafe) let activatedSession = audioSession
        // Interruption recovery: on re-activation after a Siri/cellular-call
        // interruption, re-assert the mute/hold gate on the mic track (the
        // audio unit restarts enabled by default). State read on MainActor.
        switch JarvisCallMediaFlag.current?.media {
        case .webrtc?:
            WebRTCClient.activateAudioSession(activatedSession)
        case .livekit?:
            // The same session and options; then the LiveKit engine may start (the SDK never
            // configures the session itself, see LiveKitCallClient.prepareAtLaunch).
            WebRTCClient.configureCallAudioSession(activatedSession)
            LiveKitCallClient.audioSessionDidActivate()
        case nil:
            // A push that woke the app within the launch read: the session now, the stack's part
            // once the flag is known.
            WebRTCClient.configureCallAudioSession(activatedSession)
            Task {
                if await JarvisCallMediaFlag.resolve().media == .livekit {
                    LiveKitCallClient.audioSessionDidActivate()
                } else {
                    WebRTCClient.enableAudioUnit()
                }
            }
        }
        Task { @MainActor in
            self.isCallAudioActive = true
            guard let rtc = self.media else { return }
            rtc.setMuted(rtc.isMuted)
            rtc.setHeld(rtc.isHeld)
            // Keep the toggle's state in sync with whatever the session was
            // restored to (interrupt recovery resets the override to the
            // category default; speakerEnabled re-applies it).
            self.isSpeakerOn = WebRTCClient.speakerEnabled ?? false
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        if JarvisCallMediaFlag.current?.media == .livekit { LiveKitCallClient.audioSessionDidDeactivate() }
        WebRTCClient.deactivateAudioSession(audioSession)
        Task { @MainActor in self.isCallAudioActive = false }
    }
}

// MARK: - LiveKit path (design 4.7)

extension CallManager: LiveKitCallClientDelegate {
    /// Outgoing: the start action is fulfilled and the call reported connecting at once (CallKit
    /// activates audio only after the fulfil), "connected" when the agent answers; no didActivate
    /// within 3 s ends the call.
    fileprivate func startLiveKit(_ action: CXStartCallAction, provider: CXProvider) {
        let uuid = action.callUUID
        refreshProviderConfigurationForLiveKit()
        action.fulfill()
        refreshProviderConfigurationForLiveKit()
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard self.activeCallUUID == uuid, !self.isCallAudioActive else { return }
            self.handleConnectionFailure("The iPhone didn't start the call's audio.")
        }
        Task {
            do {
                try await self.connectLiveKit()
                guard self.activeCallUUID == uuid, self.callState.hasPrefix("active") else { return }
                self.refreshProviderConfigurationForLiveKit()
                provider.reportOutgoingCall(with: uuid, connectedAt: Date())
            } catch {
                guard self.activeCallUUID == uuid else { return }
                self.handleConnectionFailure(error.localizedDescription)
            }
        }
    }

    /// Incoming, after the answer was fulfilled: the room is asked for with the push's reason. Before
    /// the first unlock after a reboot the Bearer can't be read: JARVIS's line says so, then the call ends.
    fileprivate func answerLiveKit() async {
        guard let uuid = activeCallUUID else { return }
        if JarvisCallBearerGate.decide(keychainStatus: JarvisVoiceAuth.storedTokensStatus()) == .unlockFirst {
            let deadline = Date().addingTimeInterval(10)
            while !isCallAudioActive, activeCallUUID == uuid, Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard activeCallUUID == uuid else { return }
            let line = JarvisLocalLine()
            localLine = line
            line.speak("Unlock once, sir.") { [weak self] in
                guard let self, self.activeCallUUID == uuid else { return }
                self.handleConnectionFailure(JarvisCallBearerGate.unlockFirstLine,
                                             outcome: "failed: locked since restart")
            }
            return
        }
        do {
            try await connectLiveKit()
        } catch {
            guard activeCallUUID == uuid else { return }
            handleConnectionFailure(error.localizedDescription)
        }
    }

    /// Joins the call's room (`LiveKitCallClient.start`); returns once the agent answered.
    private func connectLiveKit() async throws {
        guard let payload = pendingAnswerPayload else { return }
        callState = "connecting"
        callStart = Date()
        guard await WebRTCClient.ensureMicrophonePermission() else { throw WebRTCClient.CallError.microphoneDenied }
        let client = LiveKitCallClient(config: await JarvisCallMediaFlag.resolve())
        client.delegate = self
        client.setMuted(isCallMuted)
        client.setHeld(isCallHeld)
        media = client
        do {
            try await client.start(reason: payload.reason, chat: payload.chat)
        } catch {
            client.hangup()
            if media === client { media = nil }
            remoteAudioLevel = 0
            throw error
        }
        guard media === client else { return } // ended while connecting
        callState = client.liveCallState ?? "active"
        sessionInfo = "connected · livekit"
        CallLogStore.shared.finish(id: logEntryID, outcome: "answered")
        CallHaptics.success()
    }

    func liveKitCall(_ client: LiveKitCallClient, didChangeCallState callState: String) {
        guard media === client, self.callState.hasPrefix("active") else { return }
        self.callState = callState
    }

    func liveKitCall(_ client: LiveKitCallClient, didTranscribe line: String) {
        guard media === client else { return }
        lastTranscript = line
    }

    func liveKitCall(_ client: LiveKitCallClient, didMeasureAgentLevel level: Double) {
        guard media === client else { return }
        remoteAudioLevel = level
    }

    /// The agent hung up (goodbye, "stop") or the room closed: an answered call ends with its
    /// duration, one still connecting fails with the reason.
    func liveKitCall(_ client: LiveKitCallClient, didEnd reason: String) {
        guard media === client else { return }
        JarvisClientLog.record("call", "LiveKit call ended by the room: \(reason)")
        if callState.hasPrefix("active") {
            endActiveCall()
        } else {
            handleConnectionFailure(reason)
        }
    }
}

extension URLRequest {
    /// POST factory (avoids ambiguity with Foundation's availability-gated
    /// init(url:method:) — that one is iOS 16+ on some SDK paths).
    init(postTo url: URL) {
        self.init(url: url)
        httpMethod = "POST"
    }
}

/// The call stack's haptics (the v1 app's `Haptics`, success and error only).
@MainActor
enum CallHaptics {
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}
