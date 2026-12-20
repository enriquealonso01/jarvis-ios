import SwiftUI

/// A voice note, written with the Watch's own dictation. The words go to the marked chat
/// through the iPhone; no audio leaves the Watch.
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
