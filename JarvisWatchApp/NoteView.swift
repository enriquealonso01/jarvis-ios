import Accessibility
import SwiftUI

/// A note's confirm screen. It opens on the system dictation, so the first thing that happens is
/// the microphone; the words that come back are on screen to be changed before anything is sent,
/// with the chat they go to. Send hands them to the phone, and the screen says how that went:
/// sent, kept for a phone out of reach, or refused with the phone's reason and Send still live.
/// Ask JARVIS sends the words by itself, and stops here only when they could not go.
/// watchOS has no Speech framework, so JARVIS records nothing: only the words cross to the
/// iPhone.
///
/// A screen, not a list: the brand's obsidian (#070E14) under the words and the app's accent
/// (Jarvis Cyan) on Send. Its sizes follow Dynamic Type, and the whole of it scrolls when the
/// type is large. Nothing moves but what a change of state moves, and nothing at all under
/// Reduce Motion. Sent and kept close on their own within a second, so VoiceOver is told each
/// result as it shows.
struct NoteView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The brand's dark foundation (#070E14), as the phone's `JarvisBrand.obsidian`.
    private let obsidian = Color(red: 0x07 / 255, green: 0x0E / 255, blue: 0x14 / 255)

    var body: some View {
        @Bindable var model = WatchModel.shared
        ScrollView {
            VStack(spacing: 10) {
                switch model.noteFlow.phase {
                case .editing:
                    words($model.noteFlow.draft, to: model.selectedSession)
                    if let reason = model.noteFlow.failure { refusal(reason) }
                    Button { model.sendNote() } label: {
                        Label("Send", systemImage: "arrow.up.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.extraLarge)
                    .handGestureShortcut(.primaryAction)
                    .disabled(!model.noteFlow.canSend || !model.noteFlow.hasChat)
                    Button(role: .cancel) { model.cancelNote() } label: {
                        Text("Cancel").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.extraLarge)
                case .sending:
                    words($model.noteFlow.draft, to: model.selectedSession)
                        .disabled(true)
                        .opacity(0.6)
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Sending…")
                    }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))
                case .sent:
                    settled("checkmark.circle.fill", Text("Sent."))
                case .kept:
                    settled("tray.and.arrow.up", Text("iPhone not in reach — kept, sending when it is."))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 2)
            .padding(.bottom, 8)
        }
        .background(obsidian.ignoresSafeArea())
        .navigationTitle(Text(model.noteFlow.isAsk ? String(localized: "Ask JARVIS") : String(localized: "Voice note")))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.noteFlow.phase)
        .onChange(of: model.noteFlow.phase) { _, phase in
            announce(phase, failure: model.noteFlow.failure)
        }
        .onAppear { model.noteScreenAppeared() }
        // A back swipe takes this screen without Cancel: the model has to hear of it, or a note
        // with the phone is left with no screen to answer on.
        .onDisappear { model.noteScreenGone() }
        // Already showing when the Action button or the widget asked again: appearing again is
        // not what tells this screen, the ask's number is.
        .onChange(of: model.noteRequest) { _, _ in model.noteScreenAppeared() }
    }

    /// The words, in a box to change them in, under the chat they go to.
    private func words(_ draft: Binding<String>, to session: WatchSession?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let session {
                (Text("To") + Text(verbatim: ": " + session.title))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                // No chat marked yet (a poll snapshot with none arrived while composing): say so,
                // rather than the line vanishing under a Send that cannot go.
                Text("No chat yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("Your note", text: draft, axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.plain)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.1)))
        }
    }

    /// Why the phone did not send it, in the phone's words. The words stay, and Send is live.
    private func refusal(_ reason: String) -> some View {
        Label(reason, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.yellow)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// How a send went, said on its own: the screen closes by itself a moment later.
    private func settled(_ symbol: String, _ text: Text) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.tint)
            text
                .font(.body.weight(.medium))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .accessibilityElement(children: .combine)
    }

    /// Tells VoiceOver what just happened: the results close before a swipe could find them,
    /// and a refusal changes a screen that looks the same as it did.
    private func announce(_ phase: WatchNotePhase, failure: String?) {
        switch phase {
        case .sent: AccessibilityNotification.Announcement(String(localized: "Sent.")).post()
        case .kept:
            AccessibilityNotification.Announcement(String(localized: "iPhone not in reach — kept, sending when it is.")).post()
        case .editing:
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        case .sending: break
        }
    }
}
