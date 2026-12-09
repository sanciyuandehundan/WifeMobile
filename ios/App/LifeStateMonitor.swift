import AVFoundation
import CoreMotion
import Foundation
import Intents
import Network
import UIKit

/// Low-intrusion life & device state monitor:
/// - Motion activity (`CMMotionActivityManager`, drops `.low`, >=45s stability before switching)
/// - Headphone nod/shake gestures (8s cooldown) & sustained head_down / lying postures (>=120s, 15m cooldown)
///   via the shared `HeadPose` singleton (never creates a second `CMHeadphoneMotionManager`)
/// - Event-driven device state (low battery <15% / reset >20%, charging, lock, face-down, late-night 23:00-05:00
///   charging+locked >=15m -> `bedtime_settled`, optional runtime `INFocusStatusCenter` probe, network kind).
final class LifeStateMonitor {
    var onLifeState: (([String: Any]) -> Void)?

    private let headPose: HeadPose
    private let activityManager = CMMotionActivityManager()
    private let pedometer = CMPedometer()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "wife.lifestate.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let netQueue = DispatchQueue(label: "wife.lifestate.net", qos: .utility)

    private var motionEnabled = false
    private var deviceEnabled = false

    // Motion activity stability (>=45s)
    private var currentActivity: String?
    private var pendingActivity: String?
    private var pendingActivitySince: Date?
    private var pendingConfidence = "medium"
    private var activityCommitWork: DispatchWorkItem?

    // Head gesture & posture detection
    private var pitchPeakSign = 0
    private var pitchPeakAt: TimeInterval = -100
    private var yawPeakSign = 0
    private var yawPeakAt: TimeInterval = -100
    private var lastGestureAt: TimeInterval = -100
    private var sustainedPosture: String?
    private var postureSince: TimeInterval = 0
    private var lastPostureReportAt: TimeInterval = -10_000
    private var lastPedometerSteps = 0
    private var lastMovingAwayReportAt: TimeInterval = -100
    private var movingAwayActive = false

    // Device & network state
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var lastNetKind: String?
    private var lastNetConstrained: Bool?
    private var lowBatteryReported = false
    private var charging = false
    private var locked = false
    private var faceDown = false
    private var bedtimeSettled = false
    private var bedtimeWork: DispatchWorkItem?
    private var lastFocusActive: Bool?
    private var earbudsConnected = false
    private var lastEarbudReportAt: TimeInterval = -100
    private var lastLateNightWakeAt: TimeInterval = -10_000

    init(headPose: HeadPose = .shared) {
        self.headPose = headPose
    }

    deinit {
        configure(motionEnabled: false, deviceEnabled: false)
    }

    func configure(motionEnabled: Bool, deviceEnabled: Bool) {
        if motionEnabled != self.motionEnabled {
            self.motionEnabled = motionEnabled
            if motionEnabled { startMotionAndHead() } else { stopMotionAndHead() }
        }
        if deviceEnabled != self.deviceEnabled {
            self.deviceEnabled = deviceEnabled
            if deviceEnabled { startDeviceAndNetwork() } else { stopDeviceAndNetwork() }
        }
    }

    // MARK: - Motion Activity + Headphone Gestures/Posture

    private func startMotionAndHead() {
        headPose.onMotionSample = { [weak self] sample in
            self?.handleHeadSample(sample)
        }
        headPose.onMovingAwayChanged = { [weak self] moving, distM in
            self?.handleMovingAway(moving: moving, distanceM: distM)
        }
        headPose.setGestureMonitoring(true)

        if CMPedometer.isStepCountingAvailable() {
            lastPedometerSteps = 0
            pedometer.startUpdates(from: Date()) { [weak self] data, _ in
                guard let self, let total = data?.numberOfSteps.intValue else { return }
                DispatchQueue.main.async {
                    let delta = max(0, total - self.lastPedometerSteps)
                    self.lastPedometerSteps = total
                    if delta > 0 {
                        self.headPose.updateActivityState(isWalking: true, stepDelta: delta)
                    }
                }
            }
        }

        guard CMMotionActivityManager.isActivityAvailable() else { return }
        let auth = CMMotionActivityManager.authorizationStatus()
        guard auth != .denied && auth != .restricted else { return }
        activityManager.startActivityUpdates(to: motionQueue) { [weak self] activity in
            guard let activity else { return }
            DispatchQueue.main.async { [weak self] in
                self?.handleMotionActivity(activity)
            }
        }
    }

    private func stopMotionAndHead() {
        headPose.setGestureMonitoring(false)
        headPose.onMotionSample = nil
        headPose.onMovingAwayChanged = nil
        pedometer.stopUpdates()
        lastPedometerSteps = 0
        movingAwayActive = false
        activityManager.stopActivityUpdates()
        activityCommitWork?.cancel()
        activityCommitWork = nil
        currentActivity = nil
        pendingActivity = nil
        pendingActivitySince = nil
        sustainedPosture = nil
        pitchPeakSign = 0
        yawPeakSign = 0
    }

    private func handleMotionActivity(_ activity: CMMotionActivity) {
        guard motionEnabled, activity.confidence != .low else { return }
        guard let kind = Self.activityKind(activity) else { return }
        headPose.updateActivityState(isWalking: kind == "walking" || kind == "running")
        let conf = activity.confidence == .high ? "high" : "medium"
        if kind == currentActivity {
            pendingActivity = nil
            pendingActivitySince = nil
            activityCommitWork?.cancel()
            activityCommitWork = nil
            return
        }
        if kind != pendingActivity {
            pendingActivity = kind
            pendingActivitySince = activity.startDate
            pendingConfidence = conf
            activityCommitWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.motionEnabled, self.pendingActivity == kind else { return }
                self.currentActivity = kind
                let since = self.pendingActivitySince ?? Date()
                let confidence = self.pendingConfidence
                self.pendingActivity = nil
                self.pendingActivitySince = nil
                self.emit([
                    "motion": [
                        "activity": kind,
                        "confidence": confidence,
                        "since_ts": since.timeIntervalSince1970,
                    ]
                ])
            }
            activityCommitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
        } else {
            pendingConfidence = conf
        }
    }

    private static func activityKind(_ a: CMMotionActivity) -> String? {
        if a.automotive { return "automotive" }
        if a.cycling { return "cycling" }
        if a.running { return "running" }
        if a.walking { return "walking" }
        if a.stationary { return "stationary" }
        return nil
    }

    private func handleMovingAway(moving: Bool, distanceM: Float) {
        guard motionEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if moving && distanceM >= 1.2 {
            guard !movingAwayActive || now - lastMovingAwayReportAt >= 8.0 else { return }
            movingAwayActive = true
            lastMovingAwayReportAt = now
            let rounded = Double((distanceM * 10).rounded() / 10)
            emit(["motion": ["moving_away": true, "distance_m": rounded]])
        } else if !moving && movingAwayActive {
            movingAwayActive = false
            emit(["motion": ["moving_away": false]])
        }
    }

    private func handleHeadSample(_ sample: CMDeviceMotion) {
        guard motionEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        detectNodOrShake(sample.rotationRate, now: now)
        detectSustainedPosture(sample.attitude, now: now)
    }

    private func detectNodOrShake(_ rot: CMRotationRate, now: TimeInterval) {
        guard now - lastGestureAt >= 8.0 else { return }
        let absX = abs(rot.x)
        let absY = abs(rot.y)

        // Nod: opposite-sign pitch peaks within 0.15..0.75 s
        if absX > 1.1 && absX > absY * 1.3 {
            let sign = rot.x > 0 ? 1 : -1
            if pitchPeakSign == -sign, (0.15...0.75).contains(now - pitchPeakAt) {
                pitchPeakSign = 0
                yawPeakSign = 0
                lastGestureAt = now
                emit(["head": ["gesture": "nod"]])
                return
            } else if absX > 1.3 {
                pitchPeakSign = sign
                pitchPeakAt = now
            }
        }

        // Shake: opposite-sign yaw peaks within 0.15..0.85 s
        if absY > 1.3 && absY > absX * 1.3 {
            let sign = rot.y > 0 ? 1 : -1
            if yawPeakSign == -sign, (0.15...0.85).contains(now - yawPeakAt) {
                yawPeakSign = 0
                pitchPeakSign = 0
                lastGestureAt = now
                emit(["head": ["gesture": "shake"]])
                return
            } else if absY > 1.5 {
                yawPeakSign = sign
                yawPeakAt = now
            }
        }
    }

    private func detectSustainedPosture(_ attitude: CMAttitude, now: TimeInterval) {
        let pitchDeg = attitude.pitch * 180.0 / .pi
        let rollDeg = attitude.roll * 180.0 / .pi
        let posture: String?
        if abs(rollDeg) > 62.0 {
            posture = "lying_side"
        } else if pitchDeg > 55.0 {
            posture = "lying_back"
        } else if pitchDeg < -30.0 {
            posture = "head_down"
        } else {
            posture = nil
        }

        guard let posture else {
            sustainedPosture = nil
            return
        }
        if posture != sustainedPosture {
            sustainedPosture = posture
            postureSince = now
            return
        }
        let elapsed = now - postureSince
        if elapsed >= 120.0 && now - lastPostureReportAt >= 900.0 {
            lastPostureReportAt = now
            emit(["head": ["posture": posture, "duration_s": Int(elapsed.rounded())]])
        }
    }

    // MARK: - Device State & Network (Event-Driven)

    private func startDeviceAndNetwork() {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        device.beginGeneratingDeviceOrientationNotifications()

        charging = Self.isCharging(device.batteryState)
        locked = !UIApplication.shared.isProtectedDataAvailable
        faceDown = device.orientation == .faceDown
        bedtimeSettled = false
        earbudsConnected = PhoneAudio.shared.stereoHeadphones
        let level = device.batteryLevel
        lowBatteryReported = level >= 0 && level < 0.15
        lastFocusActive = Self.probeFocusActive()

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.batteryLevelChanged()
        })
        observers.append(center.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.batteryStateChanged()
        })
        observers.append(center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            self?.lockChanged(isLocked: true)
        })
        observers.append(center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            self?.lockChanged(isLocked: false)
        })
        observers.append(center.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.orientationChanged()
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.audioRouteChanged()
        })

        evaluateBedtimeTimer()

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let kind: String
            if path.status != .satisfied {
                kind = "none"
            } else if path.usesInterfaceType(.wifi) {
                kind = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                kind = "cellular"
            } else {
                kind = "other"
            }
            let constrained = path.isConstrained
            DispatchQueue.main.async { [weak self] in
                guard let self, self.deviceEnabled else { return }
                guard kind != self.lastNetKind || constrained != self.lastNetConstrained else { return }
                self.lastNetKind = kind
                self.lastNetConstrained = constrained
                self.emit(["network": ["kind": kind, "constrained": constrained]])
            }
        }
        monitor.start(queue: netQueue)
        pathMonitor = monitor
    }

    private func stopDeviceAndNetwork() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        bedtimeWork?.cancel()
        bedtimeWork = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetKind = nil
        lastNetConstrained = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        bedtimeSettled = false
    }

    private func batteryLevelChanged() {
        guard deviceEnabled else { return }
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return }
        if level < 0.15 && !lowBatteryReported {
            lowBatteryReported = true
            emitDeviceSnapshot()
        } else if level > 0.20 && lowBatteryReported {
            lowBatteryReported = false
        }
    }

    private func batteryStateChanged() {
        guard deviceEnabled else { return }
        let nowCharging = Self.isCharging(UIDevice.current.batteryState)
        guard nowCharging != charging else { return }
        charging = nowCharging
        if !charging && bedtimeSettled { bedtimeSettled = false }
        evaluateBedtimeTimer()
        emitDeviceSnapshot()
    }

    private func audioRouteChanged() {
        guard deviceEnabled else { return }
        let nowConnected = PhoneAudio.shared.stereoHeadphones
        let wasConnected = earbudsConnected
        earbudsConnected = nowConnected
        if nowConnected && !wasConnected {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastEarbudReportAt >= 3.0 else { return }
            lastEarbudReportAt = now
            emit(["device": ["earbud_connected": true]])
        }
    }

    private func lockChanged(isLocked: Bool) {
        guard deviceEnabled, isLocked != locked else { return }
        let wasLocked = locked
        locked = isLocked
        if !locked && bedtimeSettled { bedtimeSettled = false }
        let focus = Self.probeFocusActive()
        lastFocusActive = focus
        evaluateBedtimeTimer()
        var extra: [String: Any] = [:]
        let now = ProcessInfo.processInfo.systemUptime
        if wasLocked && !isLocked && Self.isWeeHours() && now - lastLateNightWakeAt >= 1800.0 {
            lastLateNightWakeAt = now
            extra["late_night_wake"] = true
        }
        emitDeviceSnapshot(extra: extra)
    }

    private func orientationChanged() {
        guard deviceEnabled else { return }
        let o = UIDevice.current.orientation
        guard o.isValidInterfaceOrientation || o == .faceDown || o == .faceUp else { return }
        let nowFaceDown = (o == .faceDown)
        guard nowFaceDown != faceDown else { return }
        faceDown = nowFaceDown
        emitDeviceSnapshot()
    }

    private func evaluateBedtimeTimer() {
        bedtimeWork?.cancel()
        bedtimeWork = nil
        guard deviceEnabled, charging, locked, !bedtimeSettled, Self.isLateNight() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.deviceEnabled, self.charging, self.locked, Self.isLateNight() else { return }
            self.bedtimeSettled = true
            self.emitDeviceSnapshot()
        }
        bedtimeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 900, execute: work)
    }

    private func emitDeviceSnapshot(extra: [String: Any] = [:]) {
        let level = UIDevice.current.batteryLevel
        var device: [String: Any] = [
            "charging": charging,
            "low_battery": lowBatteryReported,
            "locked": locked,
            "face_down": faceDown,
            "bedtime_settled": bedtimeSettled,
        ]
        if level >= 0 {
            device["battery_pct"] = Int((level * 100).rounded())
        }
        let focus = Self.probeFocusActive() ?? lastFocusActive
        if let focus {
            lastFocusActive = focus
            device["focus_active"] = focus
        }
        for (k, v) in extra { device[k] = v }
        emit(["device": device])
    }

    private func emit(_ sections: [String: Any]) {
        guard !sections.isEmpty else { return }
        var payload = sections
        payload["type"] = "life_state"
        payload["ts"] = Date().timeIntervalSince1970
        onLifeState?(payload)
    }

    private static func isCharging(_ state: UIDevice.BatteryState) -> Bool {
        state == .charging || state == .full
    }

    private static func isLateNight(_ date: Date = Date()) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= 23 || hour < 5
    }

    private static func isWeeHours(_ date: Date = Date()) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= 0 && hour < 5
    }

    /// Safely probes Focus/Do-Not-Disturb status without requiring a restricted entitlement on sideloaded builds.
    private static func probeFocusActive() -> Bool? {
        guard INFocusStatusCenter.default.authorizationStatus == .authorized else { return nil }
        return INFocusStatusCenter.default.focusStatus.isFocused
    }
}
