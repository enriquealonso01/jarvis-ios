import Observation
import SwiftUI

/// The messages waiting for a Hermes chat's next turn, on a host that keeps them itself, and
/// which messages sent during a turn the model has. Such a host names each message with an id
/// (`message_id` in its replies), says in `steer.applied` when one has reached the model, keeps
/// the queue over a restart and a Stop, and lists it with `session.queue`. An older host does
/// none of this: `items` stays empty and `HermesChatTurnCoordinator.queuedPrompt` holds its one
/// merged slot.
@MainActor @Observable final class HermesMessageQueue {
    struct Item: Identifiable, Equatable {
        let id: String
        /// As the chat shows a prompt: without its reference lines and mention note.
        let text: String
    }

    private(set) var items: [Item] = []

    @ObservationIgnored private let engine: HermesConversation
    /// The words of messages the model does not have yet, by id. A turn that starts from the
    /// queue only names the id, and by then the host's list no longer holds it.
    @ObservationIgnored private var texts: [String: String] = [:]
    @ObservationIgnored private var readIDs: Set<String> = []
    /// Numbers the lists asked for, so an older answer never replaces a newer one.
    @ObservationIgnored private var reads = 0

    init(engine: HermesConversation) { self.engine = engine }

    /// Takes an attach's `queued`. True when the host keeps the queue, which it lists there.
    func didReadSnapshot(_ queued: BotJSON) -> Bool {
        reads += 1
        guard let list = queued["items"].list else {
            show([])
            return false
        }
        show(list)
        return true
    }

    /// The host took `text` as message `id`, for the running turn or for the queue.
    func didSend(_ id: String, text: String) {
        if !readIDs.contains(id) { texts[id] = text }
    }

    /// The host put `text` in the queue as message `id`.
    func didQueue(_ id: String, text: String) {
        didSend(id, text: text)
        if !readIDs.contains(id), !items.contains(where: { $0.id == id }) { items.append(Self.item(id, text)) }
        refresh()
    }

    func isRead(_ id: String) -> Bool { readIDs.contains(id) }

    /// Message `id` reached the model. Returns its words when this chat knew them.
    func didRead(_ id: String) -> String? {
        readIDs.insert(id)
        if items.contains(where: { $0.id == id }) { items.removeAll { $0.id == id } }
        return texts.removeValue(forKey: id)
    }

    /// Reads the list again: another app may have added to it. A host without the call answers
    /// once and is not asked again on this connection.
    func refresh() {
        Task { [weak self] in try? await self?.read(removing: nil) }
    }

    /// Takes message `id` out of the queue. One whose turn has just started is no longer in it,
    /// and the list that comes back says so.
    func remove(_ id: String) async throws {
        try await read(removing: id)
        texts[id] = nil
    }

    private func read(removing id: String?) async throws {
        guard engine.connectionState == .connected, let runtime = engine.runtime,
              !engine.wire.unavailableMethods.contains("session.queue") else { throw BotFailure.transport }
        reads += 1
        let number = reads
        let reply = try await engine.write(.sessionQueue(sessionID: runtime, remove: id),
                                           attempt: engine.generation, runtime: runtime)
        guard number == reads else { return }
        show(reply["kept"].flag == true ? reply["items"].list ?? [] : [])
    }

    private func show(_ list: [BotJSON]) {
        let next = list.compactMap { row -> Item? in
            guard let id = row["id"].text, !id.isEmpty, !readIDs.contains(id) else { return nil }
            let text = row["text"].text ?? ""
            texts[id] = text
            return Self.item(id, text)
        }
        if next != items { items = next }
    }

    private static func item(_ id: String, _ text: String) -> Item {
        let shown = HermesChatTurnCoordinator.displayed(ChatMessage(role: "user", content: text, timestamp: nil, messageId: id))
        let words = (shown.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = (shown.attachments ?? []).compactMap(\.name).joined(separator: ", ")
        return Item(id: id, text: words.isEmpty ? files : words)
    }
}

/// The host's queued messages above the composer, each with its Remove.
struct HermesQueueStrip: View {
    let items: [HermesMessageQueue.Item]
    let onRemove: (HermesMessageQueue.Item) -> Void

    private static let shownCount = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Waiting to send")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            ForEach(items.prefix(Self.shownCount)) { item in
                HStack(spacing: 8) {
                    Text(verbatim: item.text)
                        .font(.footnote)
                        .lineLimit(2)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        onRemove(item)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Remove from queue"))
                    .accessibilityValue(item.text)
                    .accessibilityIdentifier("queue.remove")
                }
                .padding(.leading, 11)
            }
            if items.count > Self.shownCount {
                Text("\(items.count - Self.shownCount) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 11)
                    .padding(.bottom, 4)
            }
        }
        .padding(.bottom, 4)
        .chatTimelineAccessorySurface(
            fallbackMaterial: .regularMaterial,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .frame(maxWidth: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue.strip")
    }
}
