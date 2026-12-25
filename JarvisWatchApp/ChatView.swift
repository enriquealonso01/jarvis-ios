import SwiftUI

/// The marked chat: its last messages with the newest at the bottom, what JARVIS is doing about
/// the owner's last one, and the ways to answer: a recording for this chat, or one tap. The model reads the
/// chat while this screen is the stack's last, so nothing here asks for anything.
struct ChatView: View {
    private static let endID = "end"
    private static let pendingID = "pending"

    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    messages
                    status
                    replies
                    Color.clear.frame(height: 1).id(Self.endID)
                }
                .padding(.horizontal, 2)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: model.chat?.messages.last?.id, initial: true) { show(proxy) }
            .onChange(of: model.pendingMessage) { show(proxy) }
            // Back from the note screen, which covered this one while the reply was sent.
            .onAppear { show(proxy) }
        }
        .navigationTitle(Text(verbatim: model.selectedSession?.title ?? "JARVIS"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { model.tapReply() } label: { Image(systemName: "mic.fill") }
                    .accessibilityLabel(Text("Reply"))
            }
        }
    }

    /// Puts what just came at the top of the screen: JARVIS's message, so a long one is read from
    /// its start, or the owner's own, with what JARVIS is doing about it right under it.
    private func show(_ proxy: ScrollViewProxy) {
        if model.pendingMessage != nil {
            proxy.scrollTo(Self.pendingID, anchor: .top)
        } else if let last = model.chat?.messages.last {
            proxy.scrollTo(last.id, anchor: .top)
        } else {
            proxy.scrollTo(Self.endID, anchor: .bottom)
        }
    }

    @ViewBuilder private var messages: some View {
        if let chat = model.chat {
            if chat.messages.isEmpty, model.pendingMessage == nil {
                Text("No messages yet").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(chat.messages) { MessageBubble(message: $0).id($0.id) }
        } else if model.chatFailure == nil {
            ProgressView().frame(maxWidth: .infinity)
        }
        if let pending = model.pendingMessage {
            OwnerBubble(text: pending, at: nil).opacity(0.6).id(Self.pendingID)
        }
    }

    @ViewBuilder private var status: some View {
        if model.isSendingReply {
            WorkingLine(text: Text("Sending…"))
        } else if model.answerWait?.phase == .gaveUp {
            Text("No answer yet. It will be in this chat.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else if model.isJarvisWorking {
            WorkingLine(text: Text("JARVIS is working…"))
        }
        if let line = model.chatNotice ?? model.chatFailure {
            Text(line).font(.caption2).foregroundStyle(.yellow)
        }
    }

    private var replies: some View {
        VStack(spacing: 6) {
            Button { model.tapReply() } label: {
                Label("Reply", systemImage: "mic.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(QuickReply.allCases, id: \.self) { reply in
                    Button { model.sendQuickReply(reply.words) } label: {
                        Text(reply.words).font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .disabled(model.isSendingReply)
        }
        .padding(.top, 4)
    }
}

/// The answers one tap sends. JARVIS gets the words on the button.
private enum QuickReply: CaseIterable {
    case yes, no, goAhead, stop

    var words: String {
        switch self {
        case .yes: return String(localized: "Yes")
        case .no: return String(localized: "No")
        case .goAhead: return String(localized: "Go ahead")
        case .stop: return String(localized: "Stop")
        }
    }
}

private struct MessageBubble: View {
    let message: WatchChatMessage

    var body: some View {
        switch message.role {
        case .owner: OwnerBubble(text: message.text, at: message.at)
        case .jarvis: JarvisBubble(message: message)
        }
    }
}

/// JARVIS's words, the full width of the screen, with the button that reads them aloud.
private struct JarvisBubble: View {
    let message: WatchChatMessage
    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        let isSpeaking = model.speaker.speakingID == message.id
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: message.text).font(.body)
            if message.isCut {
                Text("Cut here. The rest is on iPhone.").font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                MessageTime(at: message.at)
                Spacer()
                Button { model.toggleReading(message) } label: {
                    Image(systemName: isSpeaking ? "stop.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .frame(width: 40, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(isSpeaking ? String(localized: "Stop reading") : String(localized: "Read aloud")))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct OwnerBubble: View {
    let text: String
    let at: Date?

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(verbatim: text)
                .font(.body)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor.opacity(0.3)))
            MessageTime(at: at)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("You") + Text(verbatim: ": " + text))
    }
}

/// When a message was written: the time today, with the day before that.
private struct MessageTime: View {
    let at: Date?

    var body: some View {
        if let at {
            Text(at, format: Calendar.current.isDateInToday(at) ? Self.time : Self.dayAndTime)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private static let time = Date.FormatStyle.dateTime.hour().minute()
    private static let dayAndTime = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
}

private struct WorkingLine: View {
    let text: Text

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().frame(width: 20, height: 20)
            text.font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
