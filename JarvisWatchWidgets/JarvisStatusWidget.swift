import SwiftUI
import WidgetKit

/// The Watch's Smart Stack widget: how many requests wait for the owner, how many notes wait for
/// the iPhone, and when neither does the last thing JARVIS said in the marked chat. The round one
/// is a count, or JARVIS's microphone. The Watch app writes it all into the App Group and asks for
/// a reload; nothing here reads the phone, HealthKit or the network.
struct JarvisStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "jarvis.watch.status", provider: StatusProvider()) { entry in
            StatusView(status: entry.status)
        }
        .configurationDisplayName("JARVIS")
        .description("What is waiting.")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

private struct StatusEntry: TimelineEntry {
    let date: Date
    let status: WatchWidgetStatus
}

/// One entry: what the Watch app last wrote. It reloads when the app says the counts changed.
private struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: Date(), status: WatchWidgetStatus())
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        completion(Timeline(entries: [current()], policy: .never))
    }

    private func current() -> StatusEntry {
        StatusEntry(date: Date(), status: WatchWidgetStatus.load(from: WatchWidgetStatus.sharedDefaults()))
    }
}

/// What waits, and how much of it. Labels are already in the owner's language.
private struct WaitingPart: Identifiable {
    let count: String
    let label: String
    var id: String { label }

    /// Requests first, then notes; nothing when nothing waits.
    static func parts(in status: WatchWidgetStatus) -> [WaitingPart] {
        var parts: [WaitingPart] = []
        if status.requests > 0 {
            parts.append(WaitingPart(count: status.requests.formatted(.number), label: String(localized: "Requests")))
        }
        if status.notesWaiting > 0 {
            parts.append(WaitingPart(count: status.notesWaiting.formatted(.number), label: String(localized: "Waiting for iPhone")))
        }
        return parts
    }
}

private struct StatusView: View {
    let status: WatchWidgetStatus
    @Environment(\.widgetFamily) private var family

    private var parts: [WaitingPart] { WaitingPart.parts(in: status) }

    var body: some View {
        Group {
            switch family {
            case .accessoryInline: Text(verbatim: inlineLine).privacySensitive(status.face == .lastLine)
            case .accessoryCircular: circular
            default: rectangular
            }
        }
        .widgetURL((family == .accessoryCircular ? status.circularDestination : status.destination).url)
        .containerBackground(for: .widget) { Color.clear }
    }

    /// One line, counts first: "2 Requests · 1 Waiting for iPhone", else JARVIS's last line, or
    /// the calm one.
    private var inlineLine: String {
        switch status.face {
        case .counts: return parts.map { "\($0.count) \($0.label)" }.joined(separator: " · ")
        case .lastLine: return status.lastLine
        case .calm: return String(localized: "Nothing is waiting.")
        }
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            if status.isEmpty {
                Image(systemName: "mic.fill")
                    .font(.title3)
                    .accessibilityLabel(Text("Voice note"))
            } else {
                Text(verbatim: status.waiting.formatted(.number))
                    .font(.title2.weight(.semibold))
                    .minimumScaleFactor(0.6)
                    .accessibilityLabel(Text(verbatim: inlineLine))
            }
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            switch status.face {
            case .calm:
                Label("Nothing is waiting.", systemImage: "checkmark.circle")
                    .font(.caption)
            case .lastLine:
                Label { Text(verbatim: status.chatTitle).lineLimit(1) } icon: { Image(systemName: "text.bubble.fill") }
                    .font(.caption.weight(.semibold))
                Text(verbatim: status.lastLine)
                    .font(.caption)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .privacySensitive()
            case .counts:
                ForEach(parts) { part in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: part.count)
                            .font(.title3.weight(.semibold))
                        Text(part.label)
                            .font(.caption)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}
