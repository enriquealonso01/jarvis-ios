import Foundation

/// The Watch's trace, so what happened on the wrist can be read afterwards: each line goes to the
/// unified log at once and, a moment later and in one batch, to the phone (`WatchMessage.log`),
/// which keeps it in the log it uploads to the box under the category `watchapp`. A few words
/// a line, counts and names only, never a message's words.
///
/// Lines wait in the App Group's defaults (`WatchTraceInbox`) until the link can take them, so
/// a line written before the link activated, or by the widget extension's process (a control's
/// intent run there), still reaches the phone.
@MainActor
enum WatchTrace {
    /// How long a batch gathers before it goes.
    static let batchDelay: Duration = .seconds(2)

    /// Hands lines to the link; false when it could not take them yet.
    private static var send: (([String]) -> Bool)?
    private static var pending: Task<Void, Never>?

    static func log(_ line: String) { WatchControlOpener.trace(line) }

    /// At launch: the link takes the lines from here on, and what waited goes first.
    static func connect(_ send: @escaping ([String]) -> Bool) {
        self.send = send
        WatchControlOpener.flusher = { scheduleFlush() }
        scheduleFlush()
    }

    private static func scheduleFlush() {
        guard pending == nil else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(for: batchDelay)
            pending = nil
            flush()
        }
    }

    /// Sends what waits now. Lines the link could not take go back to wait for the next try:
    /// the link's activation, the phone coming into reach, or the next line.
    static func flush() {
        guard let send else { return }
        let defaults = WatchWidgetStatus.sharedDefaults()
        let lines = WatchTraceInbox.drain(defaults)
        guard !lines.isEmpty, !send(lines) else { return }
        for line in lines { WatchTraceInbox.append(line, to: defaults) }
    }
}
