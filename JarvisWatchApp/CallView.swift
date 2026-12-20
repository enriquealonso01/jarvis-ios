import SwiftUI

/// The Watch's call screen. The iPhone has the call: its mirror says what is happening, and
/// Mute and End steer it over the link. There is no dial pad: the Watch only answers.
struct CallView: View {
    /// Set once the first call screen has been seen, so the line about the audio is said once.
    private static let audioLineKey = "watch.call.audioLineSeen"

    @AppStorage(Self.audioLineKey) private var audioLineSeen = false
    private var model: WatchModel { WatchModel.shared }
    private var center: WatchCallCenter { WatchCallCenter.shared }

    var body: some View {
        ScrollView {
            if let call = center.tracked {
                VStack(spacing: 6) {
                    Image(systemName: "waveform").font(.title2).padding(.bottom, 4)
                    Text(verbatim: "JARVIS").font(.headline)
                    Text(call.state.label).font(.caption).foregroundStyle(.secondary)
                    if let transcript = call.state.transcript, !transcript.isEmpty {
                        Text(transcript).multilineTextAlignment(.center).padding(.top, 4)
                    }
                    if !audioLineSeen {
                        Text("Audio plays on iPhone.").font(.caption2).foregroundStyle(.secondary).padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4)
            } else {
                Text("The call ended.").frame(maxWidth: .infinity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button { center.userToggledMute() } label: {
                    Image(systemName: center.tracked?.state.muted == true ? "mic.slash.fill" : "mic.fill")
                }
                .disabled(center.tracked?.isAnswered != true)
                .accessibilityLabel(Text(center.tracked?.state.muted == true ? String(localized: "Unmute") : String(localized: "Mute")))
            }
            ToolbarItem(placement: .bottomBar) {
                Button(role: .destructive) { center.endedByUser() } label: {
                    Image(systemName: "phone.down.fill")
                }
                .accessibilityLabel(Text("End"))
            }
        }
        .onDisappear { audioLineSeen = true }
        .onChange(of: center.tracked == nil) {
            if center.tracked == nil, model.stack.last == .call { model.stack.removeLast() }
        }
    }
}
