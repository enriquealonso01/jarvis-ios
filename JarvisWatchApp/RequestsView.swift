import SwiftUI

/// Every request waiting for the owner, from every chat and the JARVIS box: one list, newest
/// first, each with what became of an answer sent from here.
struct RequestsView: View {
    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        List {
            if model.store.requests.isEmpty {
                Text("Nothing is waiting.")
            }
            ForEach(model.store.requests) { request in
                NavigationLink(value: Screen.request(request.id)) {
                    RequestRow(request: request, fate: model.store.fates[request.id])
                }
            }
        }
        .navigationTitle("Requests")
    }
}

private struct RequestRow: View {
    let request: WatchRequest
    let fate: WatchRequestsStore.Fate?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(request.kind.label).font(.caption2).foregroundStyle(.secondary)
            Text(request.title.isEmpty ? request.session : request.title).lineLimit(2)
            Text(request.session).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            if let fate, fate != .sending {
                Text(fate.line).font(.caption2).foregroundStyle(.yellow).lineLimit(2)
            }
        }
    }
}

/// One request: what it is and what it asks, the phone's card's own footer, and its choices.
/// An answer goes through the iPhone, and the request leaves only when the server took it.
struct RequestView: View {
    let requestID: String
    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        List {
            if let request = model.store.requests.first(where: { $0.id == requestID }) {
                Section {
                    Text(request.kind.label).font(.caption).foregroundStyle(.secondary)
                    Text(request.title.isEmpty ? request.session : request.title)
                    if !request.subject.isEmpty {
                        Text(request.subject).font(.caption).foregroundStyle(.secondary)
                    }
                    if !request.detail.isEmpty { Text(request.detail).font(.caption) }
                    Text(request.session).font(.caption2).foregroundStyle(.secondary)
                    if let footer = request.footer {
                        Text(footer).font(.caption).foregroundStyle(.secondary)
                    }
                    if let deadline = request.deadline {
                        HStack {
                            Text("Due")
                            Spacer()
                            Text(deadline, style: .timer)
                        }
                        .font(.caption)
                    }
                }
                Section {
                    if let fate = model.store.fates[request.id], fate != .sending {
                        Text(fate.line).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(request.choices) { choice in
                        Button(role: choice.id == "deny" ? .destructive : nil) {
                            Task { await model.answer(request, choice: choice) }
                        } label: {
                            HStack {
                                Text(choice.label)
                                if model.store.fates[request.id] == .sending { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(model.store.fates[request.id] == .sending)
                    }
                }
            } else {
                Text("This request is gone.")
            }
        }
        .navigationTitle("Request")
    }
}
