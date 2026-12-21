import SwiftUI

/// A note's confirm screen. It opens on the system dictation, so the first thing that happens is
/// the microphone; the words that come back are on screen to be changed before anything is sent,
/// with the chat they go to. Send hands them to the phone, and the screen says how that went:
/// sent, kept for a phone out of reach, or refused with the phone's reason and Send still live.
/// watchOS has no Speech framework, so JARVIS records nothing: only the words cross to the
/// iPhone.
struct NoteView: View {
    var body: some View {
        @Bindable var model = WatchModel.shared
        List {
            switch model.noteFlow.phase {
            case .editing:
                Section {
                    TextField("Your note", text: $model.noteFlow.draft, axis: .vertical)
                        .lineLimit(3...8)
                    if let session = model.selectedSession {
                        HStack {
                            Text("To")
                            Spacer()
                            Text(session.title).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                if let reason = model.noteFlow.failure {
                    Section {
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                }
                Section {
                    Button { model.sendNote() } label: {
                        Label("Send", systemImage: "arrow.up.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowBackground(Color.clear)
                    .disabled(!model.noteFlow.canSend)
                }
            case .sending:
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Sending…")
                    }
                }
            case .sent:
                Section {
                    Label("Sent.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                }
            case .kept:
                Section {
                    Label("iPhone not in reach — kept, sending when it is.", systemImage: "tray.and.arrow.up")
                }
            }
        }
        .navigationTitle("Voice note")
        .toolbar {
            if model.noteFlow.phase == .editing {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { model.cancelNote() } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(Text("Cancel"))
                }
            }
        }
        .onAppear { model.noteScreenAppeared() }
        // Already showing when the Action button or the widget asked again: appearing again is
        // not what tells this screen, the ask's number is.
        .onChange(of: model.noteRequest) { model.noteScreenAppeared() }
    }
}
