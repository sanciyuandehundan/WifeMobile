import Foundation
import HealthKit
import UIKit

/// Read-only HealthKit life monitor (sleep, steps/activity, workouts, headphone audio exposure, optional Watch recovery).
/// Strictly queries only while `UIApplication.shared.isProtectedDataAvailable` is true (unlocked), and silently omits
/// any Watch-only or unavailable metrics without errors.
final class HealthLifeMonitor {
    private static let sleepNightDefaultsKey = "healthLastSleepNightKey"
    private static let workoutUUIDsDefaultsKey = "healthReportedWorkoutUUIDs"

    private static let bpmUnit = HKUnit.count().unitDivided(by: .minute())
    private static let dbUnit = HKUnit.decibelAWeightedSoundPressureLevel()

    var onHealth: (([String: Any]) -> Void)?
    var onLatestHRV: ((Double) -> Void)?

    private let store = HKHealthStore()
    private var active = false
    private var authorized = false
    private var inFlight = false
    private var unlockObserver: NSObjectProtocol?
    private var timer: DispatchSourceTimer?

    private var lastSleepNightKey: String
    private var reportedWorkouts: [String]
    private var lastActivityDay = ""
    private var lastStepsSent = 0
    private var lastActivitySentAt: TimeInterval = -10_000
    private var lastAudioAlertAt: TimeInterval = -10_800
    private var lastAudioEventUUID: String?
    private var lastRecoverySentAt: TimeInterval = -10_000

    init() {
        lastSleepNightKey = UserDefaults.standard.string(forKey: Self.sleepNightDefaultsKey) ?? ""
        reportedWorkouts = UserDefaults.standard.stringArray(forKey: Self.workoutUUIDsDefaultsKey) ?? []
    }

    deinit { stop() }

    func setActive(_ on: Bool) {
        if on { start() } else { stop() }
    }

    func start() {
        guard !active else { return }
        active = true
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let readTypes = Self.readObjectTypes()
        guard !readTypes.isEmpty else { return }
        store.requestAuthorization(toShare: nil, read: readTypes) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                self.authorized = granted
                guard granted else { return }
                self.installObserversAndTimer()
                self.refreshNow()
            }
        }
    }

    func stop() {
        active = false
        inFlight = false
        timer?.cancel()
        timer = nil
        if let observer = unlockObserver {
            NotificationCenter.default.removeObserver(observer)
            unlockObserver = nil
        }
    }

    func refreshNow() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, self.authorized, !self.inFlight else { return }
            guard UIApplication.shared.isProtectedDataAvailable else { return }
            self.runQueries()
        }
    }

    private func installObserversAndTimer() {
        if unlockObserver == nil {
            unlockObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshNow()
            }
        }
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 1800, repeating: .seconds(1800))
            t.setEventHandler { [weak self] in self?.refreshNow() }
            t.resume()
            timer = t
        }
    }

    private static func readObjectTypes() -> Set<HKObjectType> {
        var types = Set<HKObjectType>()
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        if let audioEv = HKObjectType.categoryType(forIdentifier: .headphoneAudioExposureEvent) { types.insert(audioEv) }
        let quantities: [HKQuantityTypeIdentifier] = [
            .stepCount,
            .distanceWalkingRunning,
            .activeEnergyBurned,
            .headphoneAudioExposure,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
            .environmentalAudioExposure,
            .heartRate,
        ]
        for id in quantities {
            if let q = HKObjectType.quantityType(forIdentifier: id) { types.insert(q) }
        }
        types.insert(HKObjectType.workoutType())
        return types
    }

    // MARK: - Aggregated Unlock-Safe Queries

    private func runQueries() {
        inFlight = true
        let group = DispatchGroup()
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let knownSleepKey = lastSleepNightKey
        let knownWorkouts = Set(reportedWorkouts)
        let knownAudioEventUUID = lastAudioEventUUID

        var sleepBlock: [String: Any]?
        var activityBlock: [String: Any]?
        var activitySteps = 0
        var workoutBlock: [String: Any]?
        var workoutUUID: String?
        var audioBlock: [String: Any]?
        var audioEventUUID: String?
        var recoveryBlock: [String: Any]?
        var freshHRV: Double?

        group.enter()
        querySleep(now: now, lastNightKey: knownSleepKey) { block in
            DispatchQueue.main.async {
                sleepBlock = block
                group.leave()
            }
        }

        group.enter()
        queryActivity(now: now, uptime: uptime) { block, steps in
            DispatchQueue.main.async {
                activityBlock = block
                activitySteps = steps
                group.leave()
            }
        }

        group.enter()
        queryRecentWorkout(now: now, reported: knownWorkouts) { block, uuid in
            DispatchQueue.main.async {
                workoutBlock = block
                workoutUUID = uuid
                group.leave()
            }
        }

        if uptime - lastAudioAlertAt >= 10_800 {
            group.enter()
            queryAudioExposure(now: now, lastEventUUID: knownAudioEventUUID) { block, eventUUID in
                DispatchQueue.main.async {
                    audioBlock = block
                    audioEventUUID = eventUUID
                    group.leave()
                }
            }
        }

        if uptime - lastRecoverySentAt >= 3600 {
            group.enter()
            queryRecovery(now: now) { block, hrv in
                DispatchQueue.main.async {
                    recoveryBlock = block
                    freshHRV = hrv
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.inFlight = false
            guard self.active, UIApplication.shared.isProtectedDataAvailable else { return }

            if let hrv = freshHRV {
                self.onLatestHRV?(hrv)
            }

            var payload: [String: Any] = [
                "type": "health",
                "ts": now.timeIntervalSince1970,
            ]
            if let sleepBlock, let key = sleepBlock["night_key"] as? String {
                self.lastSleepNightKey = key
                UserDefaults.standard.set(key, forKey: Self.sleepNightDefaultsKey)
                payload["sleep"] = sleepBlock
            }
            if let activityBlock {
                self.lastActivityDay = Self.dayKey(now)
                self.lastStepsSent = activitySteps
                self.lastActivitySentAt = uptime
                payload["activity"] = activityBlock
            }
            if let workoutBlock, let workoutUUID {
                self.rememberWorkout(workoutUUID)
                payload["workout"] = workoutBlock
            }
            if let audioBlock {
                self.lastAudioAlertAt = uptime
                if let audioEventUUID { self.lastAudioEventUUID = audioEventUUID }
                payload["audio_exposure"] = audioBlock
            }
            if let recoveryBlock {
                self.lastRecoverySentAt = uptime
                payload["recovery"] = recoveryBlock
            }

            if payload.count > 2 {
                self.onHealth?(payload)
            }
        }
    }

    // MARK: - 1. Sleep (schedule_inbed vs wearable_stages)

    private func querySleep(now: Date, lastNightKey: String, completion: @escaping ([String: Any]?) -> Void) {
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else {
            completion(nil)
            return
        }
        let start = now.addingTimeInterval(-24 * 3600)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: now, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        let query = HKSampleQuery(sampleType: sleepType, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) {
            _, samples, error in
            guard error == nil, let items = samples as? [HKCategorySample], !items.isEmpty else {
                completion(nil)
                return
            }
            let recent = items.filter { now.timeIntervalSince($0.endDate) <= 18 * 3600 }
            guard !recent.isEmpty else { completion(nil); return }

            var inBedSec = 0.0
            var deepSec = 0.0
            var remSec = 0.0
            var coreSec = 0.0
            var unspecSec = 0.0
            var awakeSec = 0.0
            var earliest: Date?
            var latest: Date?

            for sample in recent {
                let dur = max(0, sample.endDate.timeIntervalSince(sample.startDate))
                guard dur > 0 else { continue }
                guard let val = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { continue }
                if earliest == nil || sample.startDate < earliest! { earliest = sample.startDate }
                if latest == nil || sample.endDate > latest! { latest = sample.endDate }
                switch val {
                case .inBed: inBedSec += dur
                case .awake: awakeSec += dur
                case .asleepDeep: deepSec += dur
                case .asleepREM: remSec += dur
                case .asleepCore: coreSec += dur
                case .asleepUnspecified: unspecSec += dur
                @unknown default: break
                }
            }

            let asleepSec = deepSec + remSec + coreSec + unspecSec
            let hasWearableStages = asleepSec >= 1800
            let totalSec = hasWearableStages ? asleepSec : inBedSec
            guard totalSec >= 1800, let wakeDate = latest else {
                completion(nil)
                return
            }

            let nightKey = Self.dayKey(wakeDate)
            if nightKey == lastNightKey {
                completion(nil)
                return
            }

            var block: [String: Any] = [
                "night_key": nightKey,
                "granularity": hasWearableStages ? "wearable_stages" : "schedule_inbed",
                "wake_ts": wakeDate.timeIntervalSince1970,
            ]
            if let earliest { block["bed_start_ts"] = earliest.timeIntervalSince1970 }
            if inBedSec >= 60 { block["in_bed_min"] = Int((inBedSec / 60).rounded()) }
            if hasWearableStages {
                block["asleep_min"] = Int((asleepSec / 60).rounded())
                if deepSec >= 60 { block["deep_min"] = Int((deepSec / 60).rounded()) }
                if remSec >= 60 { block["rem_min"] = Int((remSec / 60).rounded()) }
                if coreSec >= 60 { block["core_min"] = Int((coreSec / 60).rounded()) }
                if awakeSec >= 60 { block["awake_min"] = Int((awakeSec / 60).rounded()) }
            }
            completion(block)
        }
        store.execute(query)
    }

    // MARK: - 2. Daily Activity (Steps >= +1000 & >= 20m throttle)

    private func queryActivity(now: Date, uptime: TimeInterval, completion: @escaping ([String: Any]?, Int) -> Void) {
        let today = Self.dayKey(now)
        let sameDay = today == lastActivityDay
        if sameDay && uptime - lastActivitySentAt < 1200 {
            completion(nil, lastStepsSent)
            return
        }
        guard let stepType = HKObjectType.quantityType(forIdentifier: .stepCount) else {
            completion(nil, 0)
            return
        }
        let dayStart = Calendar.current.startOfDay(for: now)
        let predicate = HKQuery.predicateForSamples(withStart: dayStart, end: now, options: .strictStartDate)

        let group = DispatchGroup()
        var steps = 0
        var distanceMeters: Double?
        var activeKcal: Double?

        group.enter()
        let stepQ = HKStatisticsQuery(quantityType: stepType, quantitySamplePredicate: predicate, options: .cumulativeSum) {
            _, stats, _ in
            if let sum = stats?.sumQuantity() {
                steps = Int(sum.doubleValue(for: .count()).rounded())
            }
            group.leave()
        }
        store.execute(stepQ)

        if let distType = HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning) {
            group.enter()
            let distQ = HKStatisticsQuery(quantityType: distType, quantitySamplePredicate: predicate, options: .cumulativeSum) {
                _, stats, _ in
                if let sum = stats?.sumQuantity() {
                    let meters = sum.doubleValue(for: .meter())
                    if meters > 0 { distanceMeters = meters.rounded() }
                }
                group.leave()
            }
            store.execute(distQ)
        }

        if let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
            group.enter()
            let kcalQ = HKStatisticsQuery(quantityType: energyType, quantitySamplePredicate: predicate, options: .cumulativeSum) {
                _, stats, _ in
                if let sum = stats?.sumQuantity() {
                    let kcal = sum.doubleValue(for: .kilocalorie())
                    if kcal > 0 { activeKcal = kcal.rounded() }
                }
                group.leave()
            }
            store.execute(kcalQ)
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { completion(nil, 0); return }
            let baselineSteps = sameDay && steps >= self.lastStepsSent ? self.lastStepsSent : 0
            let delta = steps - baselineSteps
            let firstOfDay = !sameDay && steps >= 500
            guard firstOfDay || delta >= 1000 else {
                completion(nil, steps)
                return
            }
            var block: [String: Any] = ["steps": steps]
            if let distanceMeters { block["distance_m"] = Int(distanceMeters) }
            if let activeKcal { block["active_kcal"] = Int(activeKcal) }
            completion(block, steps)
        }
    }

    // MARK: - 3. Recent Workout (>=5m, ended <=30m, not self-app, UUID dedup)

    private func queryRecentWorkout(now: Date, reported: Set<String>, completion: @escaping ([String: Any]?, String?) -> Void) {
        let start = now.addingTimeInterval(-6 * 3600)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: now, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: predicate, limit: 8, sortDescriptors: [sort]) {
            _, samples, error in
            guard error == nil, let workouts = samples as? [HKWorkout] else {
                completion(nil, nil)
                return
            }
            let ownBundle = Bundle.main.bundleIdentifier
            for workout in workouts {
                let uuid = workout.uuid.uuidString
                if reported.contains(uuid) { continue }
                if workout.duration < 300 { continue }
                let endedAgo = now.timeIntervalSince(workout.endDate)
                if endedAgo < 0 || endedAgo > 1800 { continue }
                if let ownBundle, workout.sourceRevision.source.bundleIdentifier == ownBundle { continue }

                var block: [String: Any] = [
                    "uuid": uuid,
                    "kind": Self.workoutKindName(workout.workoutActivityType),
                    "duration_min": Int((workout.duration / 60).rounded()),
                    "end_ts": workout.endDate.timeIntervalSince1970,
                ]
                if let kcalType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned),
                   let kcal = workout.statistics(for: kcalType)?.sumQuantity()?.doubleValue(for: .kilocalorie()),
                   kcal > 0 {
                    block["active_kcal"] = Int(kcal.rounded())
                }
                if let hrType = HKObjectType.quantityType(forIdentifier: .heartRate),
                   let avgHR = workout.statistics(for: hrType)?.averageQuantity()?.doubleValue(for: Self.bpmUnit),
                   (30.0...240.0).contains(avgHR) {
                    block["avg_hr"] = (avgHR * 10).rounded() / 10
                }
                completion(block, uuid)
                return
            }
            completion(nil, nil)
        }
        store.execute(query)
    }

    // MARK: - 4. Headphone Audio Exposure (>=85 dB over 15m or new exposure event, 3h cooldown)

    private func queryAudioExposure(now: Date, lastEventUUID: String?, completion: @escaping ([String: Any]?, String?) -> Void) {
        let start = now.addingTimeInterval(-15 * 60)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: now, options: [])
        let group = DispatchGroup()
        var avgDb: Double?
        var newEvent: HKCategorySample?

        if let audioType = HKObjectType.quantityType(forIdentifier: .headphoneAudioExposure) {
            group.enter()
            let avgQ = HKStatisticsQuery(quantityType: audioType, quantitySamplePredicate: predicate, options: .discreteAverage) {
                _, stats, _ in
                let value = stats?.averageQuantity()?.doubleValue(for: Self.dbUnit)
                DispatchQueue.main.async {
                    if let avg = value, avg.isFinite {
                        avgDb = (avg * 10).rounded() / 10
                    }
                    group.leave()
                }
            }
            store.execute(avgQ)
        }

        if let eventType = HKObjectType.categoryType(forIdentifier: .headphoneAudioExposureEvent) {
            group.enter()
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            let evQ = HKSampleQuery(sampleType: eventType, predicate: predicate, limit: 1, sortDescriptors: [sort]) {
                _, samples, _ in
                let candidate = samples?.first as? HKCategorySample
                DispatchQueue.main.async {
                    if let sample = candidate, sample.uuid.uuidString != lastEventUUID {
                        newEvent = sample
                    }
                    group.leave()
                }
            }
            store.execute(evQ)
        }

        group.notify(queue: .main) {
            let loud = (avgDb ?? 0) >= 85.0
            guard loud || newEvent != nil else {
                completion(nil, nil)
                return
            }
            var block: [String: Any] = ["ts": now.timeIntervalSince1970]
            if let avgDb { block["avg_db_15m"] = avgDb }
            if let ev = newEvent {
                block["event"] = true
                if let level = ev.metadata?[HKMetadataKeyAudioExposureLevel] as? HKQuantity {
                    let db = level.doubleValue(for: Self.dbUnit)
                    if db.isFinite { block["event_db"] = (db * 10).rounded() / 10 }
                }
            }
            completion(block, newEvent?.uuid.uuidString)
        }
    }

    // MARK: - 5. Optional Watch Recovery (restingHR, HRV SDNN, environmental noise; nil-omitted)

    private func queryRecovery(now: Date, completion: @escaping ([String: Any]?, Double?) -> Void) {
        let group = DispatchGroup()
        var restingHR: Double?
        var hrvMs: Double?
        var envNoiseDb: Double?

        func fetchLatest(_ id: HKQuantityTypeIdentifier, window: TimeInterval, unit: HKUnit, assign: @escaping (Double) -> Void) {
            guard let qType = HKObjectType.quantityType(forIdentifier: id) else { return }
            group.enter()
            let pred = HKQuery.predicateForSamples(withStart: now.addingTimeInterval(-window), end: now, options: [])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            let q = HKSampleQuery(sampleType: qType, predicate: pred, limit: 1, sortDescriptors: [sort]) { _, samples, error in
                var parsed: Double?
                if error == nil, let sample = samples?.first as? HKQuantitySample {
                    let value = sample.quantity.doubleValue(for: unit)
                    if value.isFinite && value > 0 {
                        parsed = (value * 10).rounded() / 10
                    }
                }
                DispatchQueue.main.async {
                    if let parsed { assign(parsed) }
                    group.leave()
                }
            }
            store.execute(q)
        }

        fetchLatest(.restingHeartRate, window: 24 * 3600, unit: Self.bpmUnit) { restingHR = $0 }
        fetchLatest(.heartRateVariabilitySDNN, window: 12 * 3600, unit: HKUnit.secondUnit(with: .milli)) { hrvMs = $0 }
        fetchLatest(.environmentalAudioExposure, window: 30 * 60, unit: Self.dbUnit) { envNoiseDb = $0 }

        group.notify(queue: .main) {
            var block: [String: Any] = [:]
            if let restingHR, (30.0...160.0).contains(restingHR) { block["resting_hr"] = restingHR }
            if let hrvMs, hrvMs < 300.0 { block["hrv_sdnn_ms"] = hrvMs }
            if let envNoiseDb, envNoiseDb >= 20.0 { block["env_noise_db"] = envNoiseDb }
            completion(block.isEmpty ? nil : block, hrvMs)
        }
    }

    // MARK: - Helpers

    private func rememberWorkout(_ uuid: String) {
        reportedWorkouts.append(uuid)
        if reportedWorkouts.count > 20 {
            reportedWorkouts.removeFirst(reportedWorkouts.count - 20)
        }
        UserDefaults.standard.set(reportedWorkouts, forKey: Self.workoutUUIDsDefaultsKey)
    }

    private static func dayKey(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private static func workoutKindName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "running"
        case .walking: return "walking"
        case .cycling: return "cycling"
        case .swimming: return "swimming"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "strength"
        case .yoga, .pilates: return "yoga"
        case .highIntensityIntervalTraining: return "hiit"
        case .hiking: return "hiking"
        case .badminton, .basketball, .tableTennis, .tennis, .soccer: return "ball_sport"
        default: return "workout"
        }
    }
}
