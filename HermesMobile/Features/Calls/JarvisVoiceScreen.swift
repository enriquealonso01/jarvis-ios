import SwiftUI

/// Presents the voice screen from anywhere (a chat's voice button, Calls, the in-call pill).
@MainActor
final class JarvisVoicePresenter: ObservableObject {
    static let shared = JarvisVoicePresenter()
    @Published var isPresented = false

    /// Opens the voice screen and, when no call is live, starts one. The conversation is a
    /// CallKit call (`CallManager.placeDirectCall`), so it keeps going with the screen locked.
    /// `chat` is the chat whose voice button asked: the host joins the call to it.
    func startConversation(chat: CallChatLink? = nil) {
        isPresented = true
        guard CallManager.shared.activeCallUUID == nil else { return }
        Task { await CallManager.shared.placeDirectCall(chat: chat) }
    }

    func reopen() { isPresented = true }
}

/// Maps the call's real state string (CallManager.callState) to what the screen shows. Ported
/// from v2's M2CallStateMapper: nothing here is driven by a timer.
enum JarvisVoicePhase: Equatable {
    case ready, connecting, listening, thinking, speaking, failed(String)

    static func from(callState: String, hasActiveCall: Bool) -> JarvisVoicePhase {
        switch callState {
        case "dialing", "ringing", "connecting": return .connecting
        case "active": return .listening
        default:
            if callState.hasPrefix("active · speaking") { return .speaking }
            if callState.hasPrefix("active ·") { return .thinking }
            if callState.hasPrefix("failed") { return .failed(callState) }
            return hasActiveCall ? .connecting : .ready
        }
    }

    var isLive: Bool {
        switch self {
        case .connecting, .listening, .thinking, .speaking: return true
        case .ready, .failed: return false
        }
    }

    var orbital: OrbitalState {
        switch self {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .responding
        case .ready, .connecting, .failed: return .idle
        }
    }
}

/// The ChatGPT-style voice conversation (requirement 4), ported from v2's V2VoiceScreen with
/// the Orbital Core mark. Closing it leaves the call running; the in-call pill brings it back.
struct JarvisVoiceScreen: View {
    @ObservedObject private var manager = CallManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var approvals = JarvisApprovalsStore.shared

    #if DEBUG
    /// Debug-only Aura demo (Maestro screenshots, Reduce Motion check): each tap of the demo
    /// button shows the next state with a synthetic voice level, and the call is ignored.
    @State private var demoStep = 0
    @State private var demoVolume = 0.0
    private let demoTicker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    private static let demoPhases: [JarvisVoicePhase] = [.connecting, .listening, .thinking, .speaking, .speaking]
    #endif

    private var phase: JarvisVoicePhase {
        #if DEBUG
        if demoStep > 0 { return Self.demoPhases[demoStep - 1] }
        #endif
        return JarvisVoicePhase.from(callState: manager.callState, hasActiveCall: manager.activeCallUUID != nil)
    }

    /// Reduce Motion preview: the demo's last step draws the still frame.
    private var forcesStillAura: Bool {
        #if DEBUG
        return demoStep == Self.demoPhases.count
        #else
        return false
        #endif
    }

    private var auraVolume: Double {
        #if DEBUG
        if demoStep > 0 { return demoVolume }
        #endif
        return manager.remoteAudioLevel
    }

    private var muted: Bool {
        #if DEBUG
        if demoStep > 0 { return false }
        #endif
        return manager.isMuted && phase.isLive
    }

    /// A LiveKit call's screen carries JARVIS's pending decisions (Approve / Deny), read every 5 s,
    /// so a tap JARVIS files during the call is answered without leaving it.
    private var showsCallApprovals: Bool {
        JarvisCallMediaFlag.current?.media == .livekit && manager.activeCallUUID != nil && phase.isLive
    }

    private var callDecisions: [JarvisApproval] {
        approvals.pending.filter { $0.kind == .decision }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: "JARVIS")
                    .font(.caption.weight(.heavy))
                    .tracking(2)
                    .foregroundStyle(JarvisBrand.iceCore)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(JarvisBrand.iceCore)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(phase.isLive ? "Back to the app, the call continues" : "Close voice")
                .accessibilityIdentifier("voice.closeButton")
            }
            #if DEBUG
            Button {
                demoStep = (demoStep + 1) % (Self.demoPhases.count + 1)
            } label: {
                Text(verbatim: demoStep == 0 ? "Aura demo" : "Aura demo \(demoStep) of \(Self.demoPhases.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JarvisBrand.jarvisCyan)
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("voice.auraDemo")
            #endif
            Spacer(minLength: 12)
            JarvisAuraView(phase: muted ? .ready : phase, volume: muted ? 0 : auraVolume,
                           isStatic: forcesStillAura)
                .opacity(muted ? 0.55 : 1)
                .accessibilityIdentifier("voice.orbital")
            Text(verbatim: title)
                .font(.title2.weight(.bold))
                .foregroundStyle(JarvisBrand.iceCore)
                .padding(.top, 28)
                .accessibilityIdentifier("voice.status")
            Text(verbatim: detail)
                .font(.footnote)
                .foregroundStyle(JarvisBrand.metallicGray)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
                .padding(.top, 8)
                .lineLimit(6)
            if showsCallApprovals, !callDecisions.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(callDecisions) { item in
                            JarvisApprovalCard(item: item, store: approvals, server: JarvisServer.address)
                        }
                    }
                }
                .frame(maxHeight: 260)
                .padding(.top, 16)
                .accessibilityIdentifier("voice.approvals")
            }
            Spacer(minLength: 12)
            controls
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JarvisBrand.obsidian.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice.screen")
        .task(id: showsCallApprovals) {
            guard showsCallApprovals else { return }
            await approvals.watchDuringCall()
        }
        #if DEBUG
        .onReceive(demoTicker) { _ in
            // A speaking-like level for the demo: bursts of syllables.
            demoVolume = demoStep == 0 ? 0 : 0.5 + 0.45 * sin(Date().timeIntervalSinceReferenceDate * 7)
        }
        #endif
    }

    private var title: String {
        if muted { return String(localized: "Microphone muted") }
        switch phase {
        case .ready: return String(localized: "Ready to talk")
        case .connecting: return String(localized: "Connecting…")
        case .listening: return String(localized: "Listening")
        case .thinking: return String(localized: "Thinking…")
        case .speaking: return String(localized: "Speaking")
        case .failed: return String(localized: "Voice unavailable")
        }
    }

    private var detail: String {
        if muted { return String(localized: "JARVIS can't hear you until you unmute.") }
        switch phase {
        case .ready:
            return String(localized: "Talk to JARVIS like a phone call. It keeps going when you lock the phone.")
        case .connecting: return String(localized: "Opening a secure voice line.")
        case .listening: return manager.lastTranscript ?? String(localized: "Go ahead, JARVIS is listening.")
        case .thinking: return String(localized: "Working on it.")
        case .speaking: return manager.lastTranscript ?? String(localized: "JARVIS is answering.")
        case .failed(let reason):
            let why = reason.replacingOccurrences(of: "failed:", with: "").trimmingCharacters(in: .whitespaces)
            return why.isEmpty ? String(localized: "The voice line couldn't connect. Try again.") : why
        }
    }

    private var controls: some View {
        HStack(spacing: 18) {
            roundButton(systemImage: muted ? "mic.slash.fill" : "mic.fill", fill: JarvisBrand.deepSurface,
                        label: muted ? "Unmute" : "Mute", id: "voice.muteButton") {
                manager.toggleMuteFromInChat()
            }
            .disabled(!phase.isLive)
            .opacity(phase.isLive ? 1 : 0.4)

            roundButton(systemImage: manager.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.1.fill",
                        fill: JarvisBrand.deepSurface, label: manager.isSpeakerOn ? "Speaker off" : "Speaker on",
                        id: "voice.speakerButton") {
                manager.setSpeaker(!manager.isSpeakerOn)
            }
            .disabled(!phase.isLive)
            .opacity(phase.isLive ? 1 : 0.4)

            if phase.isLive {
                roundButton(systemImage: "phone.down.fill", fill: .red, label: "End call", id: "voice.endButton") {
                    manager.endActiveCall()
                    dismiss()
                }
            } else {
                roundButton(systemImage: "phone.fill", fill: JarvisBrand.jarvisCyan,
                            label: phase == .ready ? "Start" : "Try again", id: "voice.startButton") {
                    Task { await manager.placeDirectCall(chat: manager.redialChat) }
                }
            }
        }
        .padding(.bottom, 12)
    }

    private func roundButton(systemImage: String, fill: Color, label: LocalizedStringKey, id: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(fill == JarvisBrand.jarvisCyan ? JarvisBrand.obsidian : JarvisBrand.iceCore)
                .frame(width: 64, height: 64)
                .background(Circle().fill(fill))
                .overlay(Circle().stroke(JarvisBrand.surfaceBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// While a call is live and the voice screen is closed: a compact pill at the top of the app
/// that shows the call's state and reopens the screen.
struct JarvisInCallPill: View {
    @ObservedObject private var manager = CallManager.shared
    @ObservedObject private var presenter = JarvisVoicePresenter.shared

    var body: some View {
        if manager.activeCallUUID != nil, !presenter.isPresented {
            let phase = JarvisVoicePhase.from(callState: manager.callState, hasActiveCall: true)
            HStack(spacing: 10) {
                OrbitalCoreView(state: phase.orbital, isStatic: true)
                    .frame(width: 28, height: 28)
                Text("JARVIS call")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(JarvisBrand.iceCore)
                Spacer(minLength: 4)
                Button {
                    manager.endActiveCall()
                } label: {
                    Image(systemName: "phone.down.fill")
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(.red))
                }
                .accessibilityLabel("End call")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(JarvisBrand.deepSurface))
            .overlay(Capsule().stroke(JarvisBrand.jarvisCyan.opacity(0.5), lineWidth: 1))
            .padding(.horizontal, 24)
            .contentShape(Capsule())
            .onTapGesture { presenter.reopen() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("voice.inCallPill")
        }
    }
}
