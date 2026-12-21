import SwiftUI

/// The Watch's home: what became of the last send, a call the iPhone is on, the notes waiting
/// for the iPhone, what is waiting for an answer, the big round mic, the chats a note can go
/// to, and the settings.
struct HomeView: View {
    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        List {
            if let notice = model.notice {
                Section {
                    Button { model.notice = nil } label: {
                        Text(notice).font(.caption).multilineTextAlignment(.leading)
                    }
                }
            }
            if let call = WatchCallCenter.shared.tracked, call.adopted {
                Section {
                    NavigationLink(value: Screen.call) { LiveCallRow(state: call.state) }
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
            Section {
                Button { model.openNote() } label: {
                    Image(systemName: "mic.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(Circle().fill(.tint))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .opacity(model.selectedSession == nil ? 0.4 : 1)
                .disabled(model.selectedSession == nil)
                .accessibilityLabel(Text("Voice note"))
            }
            Section {
                if model.isWaitingForPhone {
                    ProgressView()
                } else if model.hasNoData {
                    Text("Open JARVIS on iPhone.")
                }
                ForEach(model.sessions) { session in
                    SessionRow(session: session, isSelected: session.id == model.selectedSessionID) {
                        model.select(session)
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
    }
}

/// One chat a note can go to: its title, Profile and last line, marked when it is the one.
private struct SessionRow: View {
    let session: WatchSession
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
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
