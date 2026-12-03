import SwiftUI

/// The Sessions list's origin filter (`SessionOrigin`), under its title: one chip per origin,
/// App first and selected when the list opens, so the list leads with the chats the user
/// started by hand. Each chip counts its loaded rows and shows a dot while one of them is busy
/// or unread, so nothing that needs a look hides behind a filter. A search drops the bar and
/// looks through every origin. A chip is its name and count alone, and the dot sits on its
/// corner, so all four fit an iPhone's width side by side; larger text scrolls them.
struct SessionOriginFilterBar: View {
    /// The selected origin and what each chip shows.
    struct Model {
        let selection: Binding<SessionOrigin>
        let summaries: [SessionOrigin: SessionOriginSummary]
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: Model

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SessionOrigin.allCases) { origin in
                    chip(origin)
                }
            }
            .padding(.horizontal, 24)
        }
    }

    private func chip(_ origin: SessionOrigin) -> some View {
        let isSelected = model.selection.wrappedValue == origin
        let summary = model.summaries[origin] ?? SessionOriginSummary()
        return Button {
            guard !isSelected else { return }
            withAnimation(SessionListMotion.disclosureAnimation(reduceMotion: reduceMotion)) {
                model.selection.wrappedValue = origin
            }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: origin.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if summary.count > 0 {
                    Text(verbatim: String(summary.count))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .opacity(0.65)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .background(chipFill(isSelected: isSelected), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(isSelected ? 0.45 : 0), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if summary.needsAttention && !isSelected {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                        .offset(x: 1, y: -1)
                        .accessibilityHidden(true)
                }
            }
            // A 44-point target around the 34-point chip.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: origin, summary: summary)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("sessions.filter.\(origin.rawValue)")
    }

    private func chipFill(isSelected: Bool) -> AnyShapeStyle {
        isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(Material.thinMaterial)
    }

    /// "Calls, 8 sessions, has activity".
    static func accessibilityLabel(for origin: SessionOrigin, summary: SessionOriginSummary) -> String {
        var parts = [origin.title, String(localized: "\(summary.count) sessions")]
        if summary.needsAttention { parts.append(String(localized: "Has activity")) }
        return parts.joined(separator: ", ")
    }
}

/// A section's title in the Sessions list (`SessionListGroup`), with how many rows it holds.
/// "Active now" leads with the working tint's dot.
struct SessionGroupHeader: View {
    let group: SessionListGroup

    var body: some View {
        HStack(spacing: 6) {
            if group.kind == .active {
                Circle()
                    .fill(Color("AttentionWorking"))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(verbatim: group.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(group.kind == .active ? Color.primary : Color.secondary)
            Text(verbatim: String(group.sessions.count))
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(group.title), \(group.sessions.count)"))
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("sessions.group.\(group.kind.rawValue)")
    }
}
