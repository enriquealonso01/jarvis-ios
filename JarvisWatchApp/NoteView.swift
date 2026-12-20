import SwiftUI

/// A voice note, dictated with the Watch's own keyboard. watchOS has no Speech framework, so
/// JARVIS records nothing: the system's dictation turns speech into words, and only those words
/// go to the marked chat, through the iPhone. Below the draft wait the notes the iPhone could
/// not take yet, each with the phone's reason when it refused one.
struct NoteView: View {
    @FocusState private var writing: Bool

    private var trimmed: String {
        WatchModel.shared.noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        @Bindable var model = WatchModel.shared
        List {
            Section {
                TextField("Your note", text: $model.noteDraft, axis: .vertical)
                    .lineLimit(3...8)
                    .focused($writing)
            }
            if let session = model.selectedSession {
                Section {
                    HStack {
                        Text("To")
                        Spacer()
                        Text(session.title).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            if let reason = model.noteFailure {
                Section {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
            }
            if !model.outbox.notes.isEmpty {
                Section {
                    HStack {
                        Text("Waiting for iPhone")
                        Spacer()
                        Text(model.outbox.notes.count.formatted(.number)).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    ForEach(model.outbox.notes) { note in
                        Button { model.editHeldNote(note.id) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(note.transcript).lineLimit(2)
                                if let reason = model.outbox.refusals[note.id] {
                                    Text(reason).font(.caption2).foregroundStyle(.yellow).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Voice note")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(role: .cancel) { model.cancelNote() } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel(Text("Cancel"))
            }
            ToolbarItem(placement: .confirmationAction) {
                Button { model.sendNote() } label: {
                    Image(systemName: "checkmark")
                }
                .disabled(trimmed.isEmpty)
                .accessibilityLabel(Text("Send"))
            }
        }
        .onAppear { writing = true }
    }
}
