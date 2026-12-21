import Foundation

/// The Watch's word on how the owner slept. Read from HealthKit on the wrist each morning, once
/// the owner turns "Sleep-aware JARVIS" on, and sent to the phone as this word alone: no sample
/// leaves the Watch, and the phone keeps nothing of it either. The phone hands the word to the
/// bridge, where an agent reads it as context.
enum WatchReadiness: String, Codable, Equatable, Sendable {
    case rested
    case normal
    case recover
    /// Nothing was recorded for the night, or the feature is off. Nothing is said or sent.
    case unknown
}

/// One night's sleep as HealthKit recorded it, already summed. Foundation only, so the rule below
/// is covered by the phone's tests.
struct WatchSleepNight: Equatable, Sendable {
    /// Every stage of sleep in the night.
    var asleep: TimeInterval
    /// The deep and REM part of it, which restores most.
    var restorative: TimeInterval
    /// The night's average heart-rate variability (SDNN) in milliseconds; nil when none was recorded.
    var hrv: Double?
    /// When the night's first sleep began, and when its last sleep ended. Nil when nothing was
    /// recorded; what tells whether the night is still going (`WatchReadiness.nightIsFinished`).
    var firstAsleep: Date? = nil
    var lastAsleepEnd: Date? = nil

    static let none = WatchSleepNight(asleep: 0, restorative: 0, hrv: nil)

    /// The part of the night that was deep or REM, 0 to 1.
    var restorativeShare: Double { asleep > 0 ? restorative / asleep : 0 }

    /// The night's sleep, from its first sleep's start to its last one's end; nil when nothing
    /// was recorded. The night's heart-rate variability is the readings inside this and none
    /// from around it: one taken in the evening while winding down, or in the morning after
    /// waking, is an awake reading, not sleep's.
    var sleepWindow: DateInterval? {
        guard let first = firstAsleep, let lastEnd = lastAsleepEnd else { return nil }
        return DateInterval(start: first, end: lastEnd)
    }

    /// The night's average heart-rate variability from the readings taken around it: those
    /// inside the sleep window, and only those. Nil when the window holds none.
    func averageHeartRateVariability(from readings: [WatchHeartRateVariability]) -> Double? {
        guard let window = sleepWindow else { return nil }
        let inside = readings.filter { window.contains($0.date) }
        guard !inside.isEmpty else { return nil }
        return inside.reduce(0) { $0 + $1.milliseconds } / Double(inside.count)
    }
}

/// One heart-rate variability reading (SDNN, milliseconds) and when it was taken. It lives for
/// the moment of a read: the night's average is taken from the readings at once, and none is
/// kept, shown or sent.
struct WatchHeartRateVariability: Equatable, Sendable {
    var date: Date
    var milliseconds: Double
}

extension WatchReadiness {
    /// The rule that turns a night into a word. It is a starting point in hours and milliseconds,
    /// not Apple's own score: too little sleep, a low HRV or little deep and REM sleep is a day to
    /// recover; a long night with a good share of it is resting; the rest is a normal day. Too
    /// little to say anything is unknown, and nothing changes.
    static func derive(from night: WatchSleepNight) -> WatchReadiness {
        let hours = night.asleep / 3600
        guard hours >= 3 else { return .unknown }
        if hours < 6 { return .recover }
        if let hrv = night.hrv, hrv < 40 { return .recover }
        if night.restorativeShare < 0.2 { return .recover }
        if hours >= 7.5, night.restorativeShare >= 0.35, night.hrv.map({ $0 >= 60 }) ?? true {
            return .rested
        }
        return .normal
    }

    /// Before this hour nothing is read, whatever the night holds: the owner is most likely
    /// still asleep, and the night is still being written.
    static let earliestReadHour = 4
    /// A night fewer than this many hours long by the clock is still going: a read now would
    /// spend the day's one word on a few hours of sleep.
    static let shortestFinishedNight: TimeInterval = 5 * 3600
    /// The last sleep must be this far behind before the night counts as over: asleep until a
    /// moment ago is a night still going, even a long one.
    static let settledAfterSleep: TimeInterval = 15 * 60

    /// Whether the day is old enough to read at all. Asked before anything is asked of HealthKit,
    /// so a glance before four costs no query.
    static func isLateEnoughToRead(_ now: Date, calendar: Calendar = .current) -> Bool {
        calendar.component(.hour, from: now) >= earliestReadHour
    }

    /// Whether the night is plausibly over, so the day's one read is worth spending now. The
    /// word it gives is the whole day's (`readinessDay`), so one read at five after four hours
    /// asleep would say `recover` until midnight; left unread, the next open after a finished
    /// night reads it. A night nothing was recorded for is over whenever it is late enough: the
    /// read is spent on `unknown` rather than asked of HealthKit all day.
    static func nightIsFinished(_ night: WatchSleepNight, now: Date, calendar: Calendar = .current) -> Bool {
        guard isLateEnoughToRead(now, calendar: calendar) else { return false }
        guard let first = night.firstAsleep, let lastEnd = night.lastAsleepEnd else { return true }
        return now.timeIntervalSince(first) >= shortestFinishedNight
            && now.timeIntervalSince(lastEnd) >= settledAfterSleep
    }

    /// The day a morning's read belongs to, kept so one is read a day: the calendar date counted
    /// from four in the morning, so a glance at two does not have a half-finished night read and
    /// the real one skipped. It is also the stamp a word crosses with (`WatchMessage.readiness`):
    /// a word is today's context only on its own day, and the phone, the bridge and this file
    /// all count a day from the same hour.
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let shifted = calendar.date(byAdding: .hour, value: -4, to: date) ?? date
        let parts = calendar.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
