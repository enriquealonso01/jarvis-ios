import XCTest
@testable import HermesMobile

/// The rule that turns a night's sleep into one word (`WatchReadiness`), from sums the way
/// HealthKit gives them on the wrist. Pure, so it is covered by the phone's tests.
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
}
