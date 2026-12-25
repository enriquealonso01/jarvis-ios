import Accessibility
import SwiftUI

/// The quick note: a recording, not a text. It is already recording when it shows; Send (the
/// double tap's target) stops the clip and hands it to the iPhone, which transcribes it and opens
/// a new chat, as its own Quick Voice does. The screen then says how that went and closes by
/// itself. What cannot happen (no microphone, a phone that refused) is a line on it, never a
/// blank screen. Nothing here takes text.
///
/// The brand's obsidian (#070E14) under the app's accent (Jarvis Cyan) on Send. Its sizes follow
/// Dynamic Type, and the whole of it scrolls when the type is large. The recording look does not
/// move, and nothing at all does under Reduce Motion. VoiceOver is told each result as it shows.
struct NoteView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var model: WatchModel { WatchModel.shared }

    /// The brand's dark foundation (#070E14), as the phone's `JarvisBrand.obsidian`.
    private let obsidian = Color(red: 0x07 / 255, green: 0x0E / 255, blue: 0x14 / 255)

    var body: some View {
        let flow = model.noteFlow
        ScrollView {
            VStack(spacing: 10) { content(flow) }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 2)
                .padding(.bottom, 8)
        }
        .background(obsidian.ignoresSafeArea())
        .navigationTitle(Text(verbatim: title(flow.clip)))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: flow.phase)
        .onChange(of: flow.phase) { _, phase in announce(phase, clip: flow.clip) }
        // A back swipe takes this screen without Cancel: the model has to hear of it, or the
        // microphone would stay open with nothing showing it.
        .onDisappear { model.noteScreenGone() }
    }

    @ViewBuilder private func content(_ flow: WatchNoteFlow) -> some View {
        switch flow.phase {
        case .starting:
            destination(flow.clip.session)
            working(Text("Opening the microphone…"))
            cancel
        case .recording(let since):
            destination(flow.clip.session)
            recording(since: since)
            send
            cancel
        case .stopped(let seconds):
            destination(flow.clip.session)
            VStack(spacing: 2) {
                Text(Duration.seconds(seconds), format: .time(pattern: .minuteSecond))
                    .font(.title2.weight(.semibold).monospacedDigit())
                Text("Recording stopped.").font(.caption).foregroundStyle(.secondary)
            }
            send
            cancel
        case .blocked(let reason):
            settled("mic.slash.fill", Text(verbatim: reason), tint: .yellow)
            close
        case .tooShort:
            settled("exclamationmark.circle.fill", Text("Too short. Nothing was sent."), tint: .yellow)
        case .sending:
            destination(flow.clip.session)
            working(Text("Sending…"))
        case .queued:
            settled("iphone.slash", Text("iPhone not in reach — it goes when it is."))
        case .onItsWay:
            settled("arrow.up.circle.fill", Text("On its way. iPhone will finish it."))
        case .sent:
            settled("checkmark.circle.fill", flow.clip.session == nil ? Text("Sent to a new chat.") : Text("Sent."))
        case .failed(let reason, let mayRetry):
            settled("exclamationmark.triangle.fill", Text(verbatim: reason), tint: .yellow)
            if mayRetry { primary(Text("Try again")) }
            close
        }
    }

    private func title(_ clip: WatchClip) -> String {
        if clip.isAsk { return String(localized: "Ask JARVIS") }
        return clip.session == nil ? String(localized: "Voice note") : String(localized: "Reply")
    }

    /// Where the note goes: a new chat, or the chat it replies to.
    private func destination(_ session: WatchSession?) -> some View {
        Group {
            if let session {
                Text("To") + Text(verbatim: ": " + session.title)
            } else {
                Text("New chat")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity)
    }

    private func working(_ text: Text) -> some View {
        HStack(spacing: 8) {
            ProgressView().frame(width: 24, height: 24)
            text.font(.body.weight(.medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    /// The microphone is open: the red mark everything that records wears, and the time so far.
    private func recording(since: Date) -> some View {
        VStack(spacing: 2) {
            Text(since, style: .timer)
                .font(.title.weight(.semibold).monospacedDigit())
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                Image(systemName: "record.circle.fill")
                Text("Recording")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var send: some View { primary(Text("Send")) }

    /// The one big button, which the double tap presses too.
    private func primary(_ title: Text) -> some View {
        Button { model.sendNote() } label: {
            Label { title } icon: { Image(systemName: "arrow.up") }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.extraLarge)
        .handGestureShortcut(.primaryAction)
    }

    private var cancel: some View {
        Button(role: .cancel) { model.closeNote() } label: {
            Text("Cancel").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private var close: some View {
        Button { model.closeNote() } label: {
            Text("Close").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    /// How it went, said on its own.
    private func settled(_ symbol: String, _ text: Text, tint: Color = .accentColor) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(tint)
            text
                .font(.body.weight(.medium))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    /// Tells VoiceOver what just happened: most results close before a swipe could find them.
    private func announce(_ phase: WatchNotePhase, clip: WatchClip) {
        let line: String
        switch phase {
        case .starting, .recording, .sending: return
        case .stopped: line = String(localized: "Recording stopped.")
        case .blocked(let reason), .failed(let reason, _): line = reason
        case .tooShort: line = String(localized: "Too short. Nothing was sent.")
        case .queued: line = String(localized: "iPhone not in reach — it goes when it is.")
        case .onItsWay: line = String(localized: "On its way. iPhone will finish it.")
        case .sent: line = clip.session == nil ? String(localized: "Sent to a new chat.") : String(localized: "Sent.")
        }
        AccessibilityNotification.Announcement(line).post()
    }
}
