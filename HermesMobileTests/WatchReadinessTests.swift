import XCTest
@testable import HermesMobile

/// The rule that turns a night's sleep into one word (`WatchReadiness`), from sums the way
/// HealthKit gives them on the wrist, and when the day's one read is spent on a night. Pure, so
/// it is covered by the phone's tests.
final class WatchReadinessTests: XCTestCase {

    private func night(hours: Double, restorativeShare: Double = 0.4, hrv: Double? = 55) -> WatchSleepNight {
        let seconds = hours * 3600
        return WatchSleepNight(asleep: seconds, restorative: seconds * restorativeShare, hrv: hrv)
    }

    func testNothingRecordedOrTooLittleToSayIsUnknown() {
        XCTAssertEqual(WatchReadiness.derive(from: WatchSleepNight.none), .unknown)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 2.9)), .unknown)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 3)), .recover, "Three hours is a day to recover")
    }

    func testAShortNightALowHrvOrLittleDeepAndRemSleepIsADayToRecover() {
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 5.5)), .recover)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7, hrv: 39)), .recover)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7, restorativeShare: 0.19)), .recover)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 6.5, restorativeShare: 0.19, hrv: nil)), .recover,
                       "No HRV recorded that night changes nothing else")
    }

    func testALongNightWithGoodDeepAndRemSleepIsRested() {
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7.5, restorativeShare: 0.36, hrv: 60)), .rested)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 8.5, restorativeShare: 0.45, hrv: 80)), .rested)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 8, restorativeShare: 0.4, hrv: nil)), .rested,
                       "Without HRV the hours and stages alone decide")
    }

    func testTheRestIsANormalDay() {
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7, restorativeShare: 0.3)), .normal)
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 8, restorativeShare: 0.34, hrv: 70)), .normal,
                       "Long, but little of it deep or REM")
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7.5, restorativeShare: 0.4, hrv: 45)), .normal,
                       "Long and restored, with a middling HRV")
        XCTAssertEqual(WatchReadiness.derive(from: night(hours: 7.4, restorativeShare: 0.4, hrv: 70)), .normal,
                       "Not quite 7.5 hours")
    }

    func testTheRestorativeShareIsOfTheSleepNotTheNight() {
        let seconds = 8.0 * 3600
        XCTAssertEqual(WatchSleepNight(asleep: seconds, restorative: seconds / 2, hrv: nil).restorativeShare, 0.5, accuracy: 1e-9)
        XCTAssertEqual(WatchSleepNight.none.restorativeShare, 0, "Nothing asleep is no share, not a division by zero")
    }

    func testADayBeginsAtFourInTheMorningSoAGlanceBeforeItIsStillTheNightBefore() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func key(_ hour: Int, _ minute: Int = 0, day: Int = 21) -> String {
            WatchReadiness.dayKey(for: calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!,
                                  calendar: calendar)
        }
        XCTAssertEqual(key(9), "2026-12-21")
        XCTAssertEqual(key(0, 30), "2026-12-20", "Half past midnight is still the evening of the day before")
        XCTAssertEqual(key(3, 59), "2026-12-20")
        XCTAssertEqual(key(4), "2026-12-21")
        XCTAssertEqual(key(23, 50, day: 20), "2026-12-20", "A glance in the evening does not spend the next morning's read")
    }

    // MARK: When the day's one read is spent

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A moment in December 2026, UTC.
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testAGlanceWhileTheNightIsStillGoingDoesNotSpendTheDaysWordOnRecover() {
        // Asleep from one. At five, a glance at the wrist: four hours asleep, and still asleep
        // a moment ago. Reading now would say recover until midnight.
        let soFar = WatchSleepNight(asleep: 4 * 3600, restorative: 0, hrv: nil,
                                    firstAsleep: date(21, 1), lastAsleepEnd: date(21, 4, 55))
        XCTAssertFalse(WatchReadiness.nightIsFinished(soFar, now: date(21, 5), calendar: utc))

        // Five hours in, the hours alone do not finish it: asleep until a moment ago is a night
        // still going.
        let longer = WatchSleepNight(asleep: 5 * 3600, restorative: 0, hrv: nil,
                                     firstAsleep: date(21, 1), lastAsleepEnd: date(21, 5, 55))
        XCTAssertFalse(WatchReadiness.nightIsFinished(longer, now: date(21, 6), calendar: utc))

        // The owner woke at half six after six and a half hours, and looks at eight: the night
        // is over, and its word is the finished night's.
        let night = WatchSleepNight(asleep: 6.5 * 3600, restorative: 2 * 3600, hrv: 55,
                                    firstAsleep: date(21, 0), lastAsleepEnd: date(21, 6, 30))
        XCTAssertTrue(WatchReadiness.nightIsFinished(night, now: date(21, 8), calendar: utc))
        XCTAssertEqual(WatchReadiness.derive(from: night), .normal)

        // A short night that is over is read too: it is the day's word, recover.
        let short = WatchSleepNight(asleep: 5 * 3600, restorative: 3600, hrv: nil,
                                    firstAsleep: date(20, 23, 30), lastAsleepEnd: date(21, 4, 30))
        XCTAssertTrue(WatchReadiness.nightIsFinished(short, now: date(21, 6), calendar: utc))
        XCTAssertEqual(WatchReadiness.derive(from: short), .recover)
    }

    func testNothingIsReadBeforeFourWhateverTheNightHolds() {
        // Eight hours, up at three: at half three it is too early to be the day.
        let night = WatchSleepNight(asleep: 8 * 3600, restorative: 3 * 3600, hrv: 70,
                                    firstAsleep: date(20, 19), lastAsleepEnd: date(21, 3))
        XCTAssertFalse(WatchReadiness.nightIsFinished(night, now: date(21, 3, 30), calendar: utc))
        XCTAssertTrue(WatchReadiness.nightIsFinished(night, now: date(21, 4), calendar: utc))
    }

    func testANightNothingWasRecordedForIsOverOnceItIsLateEnough() {
        XCTAssertFalse(WatchReadiness.nightIsFinished(.none, now: date(21, 3, 59), calendar: utc))
        XCTAssertTrue(WatchReadiness.nightIsFinished(.none, now: date(21, 4), calendar: utc),
                      "The day's read is spent on unknown, rather than asked of HealthKit on every glance")
    }

    // MARK: The night's heart-rate variability

    private func reading(_ milliseconds: Double, onDay day: Int, _ hour: Int, _ minute: Int = 0) -> WatchHeartRateVariability {
        WatchHeartRateVariability(date: date(day, hour, minute), milliseconds: milliseconds)
    }

    func testOnlyTheReadingsInsideTheSleepWindowAreTheNightsHeartRateVariability() {
        // Asleep from ten past eleven to twenty to eight. A reading at half eight in the evening,
        // winding down, and one at half nine in the morning, awake, are around the night, not of
        // it: averaged in, they pull the night under the 40 ms that says recover.
        let night = WatchSleepNight(asleep: 8 * 3600, restorative: 3 * 3600, hrv: nil,
                                    firstAsleep: date(20, 23, 10), lastAsleepEnd: date(21, 7, 40))
        let readings = [reading(20, onDay: 20, 20, 30), reading(23, onDay: 20, 23), reading(48, onDay: 20, 23, 30),
                        reading(52, onDay: 21, 3), reading(50, onDay: 21, 7), reading(21, onDay: 21, 9, 30)]
        XCTAssertEqual(night.averageHeartRateVariability(from: readings) ?? 0, 50, accuracy: 1e-9,
                       "48, 52 and 50: the readings from the first sleep's start to the last one's end")

        var slept = night
        slept.hrv = night.averageHeartRateVariability(from: readings)
        XCTAssertEqual(WatchReadiness.derive(from: slept), .normal, "Not recover, which the awake readings would have said")

        // A night with no reading inside its sleep has none: readings from the evening before it
        // are not the night's, whoever takes them.
        let unread = WatchSleepNight(asleep: 8 * 3600, restorative: 3 * 3600, hrv: nil,
                                     firstAsleep: date(20, 23), lastAsleepEnd: date(21, 7))
        XCTAssertNil(unread.averageHeartRateVariability(from: [reading(45, onDay: 20, 21), reading(47, onDay: 21, 8)]))

        // Nothing recorded is no window, so no reading is the night's.
        XCTAssertNil(WatchSleepNight.none.averageHeartRateVariability(from: readings))
    }
}
