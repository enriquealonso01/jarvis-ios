import Foundation
import HealthKit

/// Reads last night's sleep from HealthKit, on the wrist. Only sums leave this file
/// (`WatchSleepNight`): no sample is kept, shown or sent. The store is opened on the first read,
/// and a read happens only once the owner turned "Sleep-aware JARVIS" on, so a Watch that never
/// did asks HealthKit for nothing.
@MainActor
final class WatchSleepReader {
    private static let sleepType = HKCategoryType(.sleepAnalysis)
    private static let heartRateVariability = HKQuantityType(.heartRateVariabilitySDNN)

    private var store: HKHealthStore?

    /// Asks to read sleep and heart-rate variability. HealthKit prompts only for a type the
    /// owner has not decided on yet, and answers without asking from then on, so it is asked
    /// once. False when this Watch has no HealthKit at all.
    func requestPermission() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        let store = open()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            store.requestAuthorization(toShare: [], read: [Self.sleepType, Self.heartRateVariability]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    /// The night that ended this morning: sleep from six the evening before until one in the
    /// afternoon, cut off at now, and the sleep window's average heart-rate variability (SDNN,
    /// milliseconds). Zeros mean nothing was recorded, which is also what a refused permission
    /// reads like. When the night's first sleep began and its last ended come with the sums:
    /// the night may still be going, and `WatchReadiness.nightIsFinished` says.
    func lastNight(now: Date = Date()) async -> WatchSleepNight {
        guard HKHealthStore.isHealthDataAvailable() else { return .none }
        let store = open()
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: now)
        let evening = calendar.date(byAdding: .hour, value: -6, to: midnight) ?? now
        let latest = min(calendar.date(byAdding: .hour, value: 13, to: midnight) ?? now, now)
        var night = await sleep(from: evening, to: latest, in: store)
        let readings = await variabilityReadings(of: night, in: store)
        night.hrv = night.averageHeartRateVariability(from: readings)
        return night
    }

    private func open() -> HKHealthStore {
        if let store { return store }
        let store = HKHealthStore()
        self.store = store
        return store
    }

    /// Sleep, summed by stage, from the first sleep's start to the last one's end. In bed and
    /// awake are stages of the night too, but not sleep; deep and REM are the part that
    /// restores most.
    private func sleep(from start: Date, to end: Date, in store: HKHealthStore) async -> WatchSleepNight {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        return await withCheckedContinuation { (continuation: CheckedContinuation<WatchSleepNight, Never>) in
            let query = HKSampleQuery(sampleType: Self.sleepType, predicate: predicate, limit: HKObjectQueryNoLimit,
                                      sortDescriptors: nil) { _, samples, _ in
                var night = WatchSleepNight.none
                for sample in samples ?? [] {
                    guard let sample = sample as? HKCategorySample,
                          let stage = HKCategoryValueSleepAnalysis(rawValue: sample.value),
                          HKCategoryValueSleepAnalysis.allAsleepValues.contains(stage) else { continue }
                    let length = sample.endDate.timeIntervalSince(sample.startDate)
                    night.asleep += length
                    if stage == .asleepDeep || stage == .asleepREM { night.restorative += length }
                    night.firstAsleep = min(night.firstAsleep ?? sample.startDate, sample.startDate)
                    night.lastAsleepEnd = max(night.lastAsleepEnd ?? sample.endDate, sample.endDate)
                }
                continuation.resume(returning: night)
            }
            store.execute(query)
        }
    }

    /// The heart-rate variability readings inside the night's sleep window, and none from the
    /// evening before it or the morning after: awake readings are not the night's. None when
    /// the night recorded no sleep.
    private func variabilityReadings(of night: WatchSleepNight, in store: HKHealthStore) async -> [WatchHeartRateVariability] {
        guard let window = night.sleepWindow else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: window.start, end: window.end, options: [])
        return await withCheckedContinuation { (continuation: CheckedContinuation<[WatchHeartRateVariability], Never>) in
            let query = HKSampleQuery(sampleType: Self.heartRateVariability, predicate: predicate, limit: HKObjectQueryNoLimit,
                                      sortDescriptors: nil) { _, samples, _ in
                let readings = (samples ?? []).compactMap { sample -> WatchHeartRateVariability? in
                    guard let sample = sample as? HKQuantitySample else { return nil }
                    return WatchHeartRateVariability(date: sample.startDate,
                                                     milliseconds: sample.quantity.doubleValue(for: .secondUnit(with: .milli)))
                }
                continuation.resume(returning: readings)
            }
            store.execute(query)
        }
    }
}
