import SwiftUI

/// The Watch's home: what became of the last send, a call the iPhone is on, JARVIS's last words in
/// the marked chat, the big round mic with Ask JARVIS under it (each records for a new chat), what
/// is waiting for an answer, what waits for the iPhone, the chats to open, and the settings.
struct HomeView: View {
    private var model: WatchModel { WatchModel.shared }
    /// The waiting text that was tapped, to send again or drop.
    @State private var heldNote: WatchVoiceNote?

    var body: some View {
        List {
            if let notice = model.notice {
                Section {
                    Button { model.notice = nil } label: {
                        Text(notice).font(.caption).multilineTextAlignment(.leading)
                    }
                }
            }
            if model.linkReady, !model.isReachable {
                // Said, rather than every send quietly waiting.
                Section {
                    Label("iPhone not in reach — notes wait here until it is.", systemImage: "iphone.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let call = WatchCallCenter.shared.tracked, call.adopted {
                Section {
                    NavigationLink(value: Screen.call) { LiveCallRow(state: call.state) }
                }
            }
            if let session = model.selectedSession, let line = model.chat?.lastLine {
                Section {
                    Button { model.openChat() } label: { LatestCard(title: session.title, line: line) }
                }
            }
            Section {
                Button { model.tapMic() } label: {
                    Image(systemName: "mic.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(Circle().fill(.tint))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .accessibilityLabel(Text("Voice note"))
                .handGestureShortcut(.primaryAction)
                Button { model.tapMic(asking: true) } label: {
                    Label("Ask JARVIS", systemImage: "waveform")
                }
            }
            Section {
                NavigationLink(value: Screen.requests) {
                    HStack {
                        Text("Requests")
                        Spacer()
                        if !model.store.requests.isEmpty {
                            Text(model.store.requests.count.formatted(.number)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if model.notesWaiting > 0 {
                Section {
                    HStack {
                        Text("Waiting for iPhone")
                        Spacer()
                        Text(model.notesWaiting.formatted(.number)).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    ForEach(model.outbox.notes) { note in
                        Button { heldNote = note } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: note.transcript).lineLimit(2)
                                if let reason = model.outbox.refusals[note.id] {
                                    Text(verbatim: reason).font(.caption2).foregroundStyle(.yellow).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
            Section {
                if model.isWaitingForPhone {
                    ProgressView()
                } else if model.hasNoData {
                    Text("Open JARVIS on iPhone.")
                }
                ForEach(model.sessions) { session in
                    SessionRow(session: session, isSelected: session.id == model.selectedSessionID) {
                        model.openChat(session)
                    }
                }
            }
            Section {
                NavigationLink(value: Screen.settings) {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .navigationTitle(Text(verbatim: "JARVIS"))
        .confirmationDialog(Text(verbatim: heldNote?.transcript ?? ""),
                            isPresented: Binding(get: { heldNote != nil }, set: { if !$0 { heldNote = nil } }),
                            titleVisibility: .visible, presenting: heldNote) { note in
            Button("Try again") { model.retryHeldNote(note.id) }
            Button("Delete", role: .destructive) { model.dropHeldNote(note.id) }
        }
    }
}

/// The last thing JARVIS said in the marked chat.
private struct LatestCard: View {
    let title: String
    let line: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Latest from JARVIS").font(.caption2).foregroundStyle(.tint)
            Text(verbatim: title).font(.headline).lineLimit(1)
            Text(verbatim: line).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
    }
}

/// One chat to open: its title, Profile and opening words, marked when it is the one notes go to.
private struct SessionRow: View {
    let session: WatchSession
    let isSelected: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).lineLimit(1)
                    Text(session.profile).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    if !session.preview.isEmpty {
                        Text(session.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if isSelected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
    }
}

/// A call the iPhone is on, which the Watch can follow from its call screen.
private struct LiveCallRow: View {
    let state: WatchCallState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("JARVIS call", systemImage: "phone.fill")
            Text(state.label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
