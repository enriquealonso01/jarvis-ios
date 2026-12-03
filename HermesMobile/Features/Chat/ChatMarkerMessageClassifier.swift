import Foundation

/// Marker messages the agent emits around context compaction. The server sends
/// them as plain role-based messages with no structured flag, so — like the web
/// UI (`_isContextCompactionMessage` / `_isPreservedCompressionTaskListMessage`
/// in `ui.js`) — we detect them by content prefix.
enum ChatMarkerMessageKind: Equatable {
    case contextCompaction
    case preservedTaskList
    /// Synthesized "Context compaction · Reference only" anchor card built from
    /// session-level `compression_anchor_*` metadata — never produced by
    /// `classify`, which only sees literal marker messages.
    case compressionReference
    /// JARVIS: a turn the system wrote into the chat, not the user (`JarvisAutomationNote`).
    case automation(JarvisAutomationNote)

    var title: String {
        switch self {
        case .contextCompaction, .compressionReference:
            return String(localized: "Context compaction")
        case .preservedTaskList:
            return String(localized: "Preserved task list")
        case .automation(let note):
            return note.title
        }
    }
}

/// A message the system put into a chat as a user turn: a background job reporting back, the
/// keep-alive loop continuing a goal, a scheduled job's output, an answer given on the Approvals
/// page. The host stores each as a `user` row, some with a `display_kind`, most told only by
/// the bracketed line they open with. The chat shows them as a collapsed note, never as a
/// bubble of the user's own, so nothing reads as if they had typed it.
enum JarvisAutomationNote: String, Equatable, CaseIterable, Sendable {
    case backgroundProcess
    case goalContinuation
    case restatedRequest
    case approvalAnswer
    case scheduledJob
    case delegation
    case voiceSystem
    case notice

    var title: String {
        switch self {
        case .backgroundProcess: String(localized: "Background job")
        case .goalContinuation: String(localized: "JARVIS kept going")
        case .restatedRequest: String(localized: "Request carried over")
        case .approvalAnswer: String(localized: "Approval answered")
        case .scheduledJob: String(localized: "Scheduled job")
        case .delegation: String(localized: "Agents reported back")
        case .voiceSystem: String(localized: "Voice system")
        case .notice: String(localized: "System note")
        }
    }

    var systemImage: String {
        switch self {
        case .backgroundProcess: "terminal"
        case .goalContinuation: "arrow.triangle.2.circlepath"
        case .restatedRequest: "arrow.uturn.forward"
        case .approvalAnswer: "checkmark.seal"
        case .scheduledJob: "calendar.badge.clock"
        case .delegation: "person.2"
        case .voiceSystem: "waveform"
        case .notice: "info.circle"
        }
    }

    /// The host's `display_kind` values that mark a system-written user row.
    private static let displayKinds: [String: JarvisAutomationNote] = [
        "process_complete": .backgroundProcess,
        "internal_notification": .notice
    ]

    /// The bracketed openings the box's own systems write, lowercased, longest reading first.
    private static let prefixes: [(prefix: String, note: JarvisAutomationNote)] = [
        ("[important: background process", .backgroundProcess),
        ("[continuing toward your standing goal", .goalContinuation),
        ("[still in progress", .restatedRequest),
        ("[approval a-", .approvalAnswer),
        ("[cronjob \"", .scheduledJob),
        ("[cron delivery:", .scheduledJob),
        ("[async delegation", .delegation),
        ("[voice call \u{2014}", .voiceSystem),
        ("[voice improvement review", .voiceSystem)
    ]

    /// The note a `user` row is, by its text's opening or its `display_kind`; nil for anything
    /// the user wrote, a steer and a delegation delivery (which has its own card) included.
    static func classify(text: String, displayKind: String?) -> JarvisAutomationNote? {
        let kind = displayKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard kind != ChatMessage.steerDisplayKind, kind != HermesDelegationCompletion.displayKind else { return nil }
        let opening = text.drop(while: \.isWhitespace).prefix(64).lowercased()
        if let match = prefixes.first(where: { opening.hasPrefix($0.prefix) }) { return match.note }
        return displayKinds[kind]
    }

    /// The collapsed line: the host's own short text for the row when it sent one
    /// (`display_metadata.display_text`), else the row's first line without its brackets.
    static func summary(text: String, displayText: String?) -> String {
        let shown = displayText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !shown.isEmpty { return shown }
        let firstLine = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t"))
    }
}

enum ChatMarkerMessageClassifier {
    private static let preservedTaskListPrefix = "[your active task list was preserved across context compression]"
    private static let contextCompactionPrefixes = ["[context compaction", "context compaction"]

    static func classify(_ message: ChatMessage) -> ChatMarkerMessageKind? {
        guard let role = message.role, role != "tool" else { return nil }

        let text = trimmedContent(of: message)

        if role == "user", hasCaseInsensitivePrefix(text, preservedTaskListPrefix) {
            return .preservedTaskList
        }

        if isContextCompactionText(text) {
            return .contextCompaction
        }

        if role == "user", let note = JarvisAutomationNote.classify(text: text, displayKind: message.displayKind) {
            return .automation(note)
        }

        return nil
    }

    /// Mirrors the web UI's `_isContextCompactionText`: true when the text is
    /// itself a literal compaction marker (used both for classification and to
    /// gate the synthesized reference card).
    static func isContextCompactionText(_ text: String?) -> Bool {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return contextCompactionPrefixes.contains { hasCaseInsensitivePrefix(trimmed, $0) }
    }

    /// The card body with the preserved-task-list marker line stripped, so the
    /// preview/expanded text starts at the actual task list (mirrors the web
    /// UI's `_preservedCompressionTaskListPreview`).
    static func cardBody(for kind: ChatMarkerMessageKind, content: String?) -> String {
        let text = (content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        guard kind == .preservedTaskList,
              let markerRange = text.range(
                of: preservedTaskListPrefix,
                options: [.caseInsensitive, .anchored]
              )
        else {
            return text
        }

        return String(text[markerRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimmedContent(of message: ChatMessage) -> String {
        (message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasCaseInsensitivePrefix(_ text: String, _ prefix: String) -> Bool {
        text.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
    }
}
