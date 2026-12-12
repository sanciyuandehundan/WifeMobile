import AVFoundation
import CoreMotion
import Foundation
import Intents
import Network
import UIKit

/// Low-intrusion life & device state monitor:
/// - Motion activity (`CMMotionActivityManager`, drops `.low`, >=45s stability before switching)
///   and relative-altitude stairs detection (`CMAltimeter`, +9.0m in 120s while walking)
/// - Headphone nod/shake gestures (8s cooldown), sustained postures (>=120s, 15m cooldown), and
///   4 continuous head micro-motions (`bed_tossing`, `chair_lean_back`, `desk_head_rest`, `rhythmic_bob`)
///   via the shared `HeadPose` singleton (never creates a second `CMHeadphoneMotionManager`)
/// - Event-driven device state (low battery, charging + bedtime/morning charger edge events, lock,
///   face-down, dark-room screen brightness <0.08 at night, phone-above-face posture while unlocked,
///   objective `single_earbud_off` route event, late-night bedtime/wake, focus, network kind).
final class LifeStateMonitor {
    var onLifeState: (([String: Any]) -> Void)?

    private let headPose: HeadPose
    private let activityManager = CMMotionActivityManager()
    private let pedometer = CMPedometer()
    private let altimeter = CMAltimeter()
    private let phoneAttitudeMotion = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "wife.lifestate.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let netQueue = DispatchQueue(label: "wife.lifestate.net", qos: .utility)

    private var motionEnabled = false
    private var deviceEnabled = false

    // Motion activity stability (>=45s) & barometer stairs climbing
    private var currentActivity: String?
    private var pendingActivity: String?
    private var pendingActivitySince: Date?
    private var pendingConfidence = "medium"
    private var activityCommitWork: DispatchWorkItem?
    private var lastPedometerSteps = 0
    private var lastPedometerStepAt: TimeInterval = -100
    private var altitudeWindow: [(t: TimeInterval, meters: Double)] = []
    private var lastStairsReportAt: TimeInterval = -10_000
    private var lastMovingAwayReportAt: TimeInterval = -100
    private var movingAwayActive = false

    // Head gesture, posture & continuous micro-motion detection (via shared HeadPose)
    private var pitchPeakSign = 0
    private var pitchPeakAt: TimeInterval = -100
    private var yawPeakSign = 0
    private var yawPeakAt: TimeInterval = -100
    private var lastGestureAt: TimeInterval = -100
    private var sustainedPosture: String?
    private var postureSince: TimeInterval = 0
    private var lastPostureReportAt: TimeInterval = -10_000

    // Deliberate horizontal head-turn trajectory (distinct from rapid shake):
    // |yaw_deg| >= 24° held >= 0.40s -> turn_dir ("right"/"left"), 4.0s same-direction cooldown;
    // return to |yaw_deg| <= 10° held >= 0.35s -> turn_dir "center" once.
    private var turnCandidateDir: String?
    private var turnCandidateSince: TimeInterval?
    private var reportedTurnDir: String?
    private var lastTurnDir: String?
    private var lastTurnReportAt: TimeInterval = -100
    private var centerCandidateSince: TimeInterval?
    private var lastShakeSuppressAt: TimeInterval = -100

    // 1) bed_tossing: roll crossing ±45° >= 3 times in 5m window (15m cooldown)
    private var bedRollSide = 0
    private var bedRollFlipTimes: [TimeInterval] = []
    private var lastBedTossingAt: TimeInterval = -10_000

    // 2) chair_lean_back: desk mode or >=20m work, pitch rises to >= +25° within 2s and holds >=4s (10m cooldown)
    private var deskWorkSince: TimeInterval?
    private var recentPitchSamples: [(t: TimeInterval, pitch: Double)] = []
    private var leanBackHoldSince: TimeInterval?
    private var lastChairLeanBackAt: TimeInterval = -10_000

    // 3) desk_head_rest: desk mode, pitch < -55° and near-still >= 30s (15m cooldown)
    private var deskRestSince: TimeInterval?
    private var lastDeskHeadRestAt: TimeInterval = -10_000

    // 4) rhythmic_bob: audio active, gentle 0.8-2.4 Hz oscillation >= 8s, non-walking (15m cooldown)
    private var bobLastSign = 0
    private var bobLastPeakAt: TimeInterval = -100
    private var bobStartAt: TimeInterval?
    private var bobHalfCycles = 0
    private var lastRhythmicBobAt: TimeInterval = -10_000

    // Device & network state
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var lastNetKind: String?
    private var lastNetConstrained: Bool?
    private var lowBatteryReported = false
    private var charging = false
    private var chargingSince: Date?
    private var locked = false
    private var faceDown = false
    private var bedtimeSettled = false
    private var bedtimeWork: DispatchWorkItem?
    private var lastFocusActive: Bool?
    private var earbudsConnected = false
    private var lastEarbudChannelCount = 0
    private var lastEarbudReportAt: TimeInterval = -100
    private var lastSingleEarbudOffAt: TimeInterval = -100
    private var lastLateNightWakeAt: TimeInterval = -10_000
    private var lastDarkRoomScreenAt: TimeInterval = -10_000
    private var phoneAboveFaceSince: TimeInterval?
    private var lastPhoneMicroMoveAt: TimeInterval = -100
    private var lastPhoneAboveFaceAt: TimeInterval = -10_000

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

    // MARK: - Motion Activity + Barometer + Headphone Gestures/Micro-Motions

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
                        self.lastPedometerStepAt = ProcessInfo.processInfo.systemUptime
                        self.headPose.updateActivityState(isWalking: true, stepDelta: delta)
                    }
                }
            }
        }

        if CMAltimeter.isRelativeAltitudeAvailable() {
            altitudeWindow.removeAll()
            altimeter.startRelativeAltitudeUpdates(to: motionQueue) { [weak self] data, _ in
                guard let self, let meters = data?.relativeAltitude.doubleValue else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.handleAltitudeSample(meters)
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
        altimeter.stopRelativeAltitudeUpdates()
        altitudeWindow.removeAll()
        lastPedometerSteps = 0
        lastPedometerStepAt = -100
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
        resetMicroMotionState()
    }

    private func resetMicroMotionState() {
        bedRollSide = 0
        bedRollFlipTimes.removeAll()
        deskWorkSince = nil
        recentPitchSamples.removeAll()
        leanBackHoldSince = nil
        deskRestSince = nil
        bobLastSign = 0
        bobLastPeakAt = -100
        bobStartAt = nil
        bobHalfCycles = 0
        turnCandidateDir = nil
        turnCandidateSince = nil
        reportedTurnDir = nil
        lastTurnDir = nil
        lastTurnReportAt = -100
        centerCandidateSince = nil
        lastShakeSuppressAt = -100
    }

    private func handleAltitudeSample(_ meters: Double) {
        guard motionEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        altitudeWindow.append((now, meters))
        altitudeWindow.removeAll { now - $0.t > 120.0 }
        guard let minMeters = altitudeWindow.map(\.meters).min() else { return }
        let deltaMeters = meters - minMeters
        let isWalkingNow = (currentActivity == "walking"
                            || pendingActivity == "walking"
                            || headPose.isWalking
                            || (now - lastPedometerStepAt <= 30.0))
        if isWalkingNow && deltaMeters >= 9.0 && now - lastStairsReportAt >= 600.0 {
            lastStairsReportAt = now
            altitudeWindow.removeAll()
            let floors = max(3, Int((deltaMeters / 3.0).rounded()))
            emit(["motion": ["stairs_climbed_floors": floors]])
        }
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
        if let yawDeg = headPose.currentRelativeYawDegrees {
            detectHeadTurn(yawDeg: yawDeg, yawRate: sample.rotationRate.y, now: now)
        }
        detectSustainedPosture(sample.attitude, now: now)
        detectMicroMotions(sample, now: now)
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
                lastShakeSuppressAt = now
                turnCandidateDir = nil
                turnCandidateSince = nil
                centerCandidateSince = nil
                emit(["head": ["gesture": "shake"]])
                return
            } else if absY > 1.5 {
                yawPeakSign = sign
                yawPeakAt = now
            }
        }
    }

    /// Detects deliberate horizontal head turns relative to the forward anchor while rejecting rapid `shake` gestures.
    private func detectHeadTurn(yawDeg: Float, yawRate: Double, now: TimeInterval) {
        // Suppress during rapid yaw oscillation / recent shake so shake never falsely triggers turn_dir
        if now - lastShakeSuppressAt < 1.2 || abs(yawRate) > 1.5 {
            turnCandidateDir = nil
            turnCandidateSince = nil
            centerCandidateSince = nil
            return
        }

        let absYaw = abs(yawDeg)
        if absYaw >= 24.0 {
            centerCandidateSince = nil
            let dir = yawDeg > 0 ? "right" : "left"
            if turnCandidateDir != dir {
                turnCandidateDir = dir
                turnCandidateSince = now
                return
            }
            if let since = turnCandidateSince, now - since >= 0.40 {
                let sameDirCooling = (lastTurnDir == dir) && (now - lastTurnReportAt < 4.0)
                if !sameDirCooling && reportedTurnDir != dir {
                    reportedTurnDir = dir
                    lastTurnDir = dir
                    lastTurnReportAt = now
                    emit(["head": ["turn_dir": dir, "yaw_deg": Int(yawDeg.rounded())]])
                }
            }
        } else if absYaw <= 10.0 {
            turnCandidateDir = nil
            turnCandidateSince = nil
            guard reportedTurnDir != nil else {
                centerCandidateSince = nil
                return
            }
            if centerCandidateSince == nil {
                centerCandidateSince = now
            } else if let since = centerCandidateSince, now - since >= 0.35 {
                reportedTurnDir = nil
                centerCandidateSince = nil
                emit(["head": ["turn_dir": "center", "yaw_deg": Int(yawDeg.rounded())]])
            }
        } else {
            turnCandidateDir = nil
            turnCandidateSince = nil
            centerCandidateSince = nil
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

    private func detectMicroMotions(_ sample: CMDeviceMotion, now: TimeInterval) {
        let pitchDeg = sample.attitude.pitch * 180.0 / .pi
        let rollDeg = sample.attitude.roll * 180.0 / .pi
        let rot = sample.rotationRate
        let rotMag = sqrt(rot.x * rot.x + rot.y * rot.y + rot.z * rot.z)
        let walking = headPose.isWalking || currentActivity == "walking" || currentActivity == "running"

        // 1. bed_tossing: lying zone, roll flips across ±45° >= 3 times in 5m window (15m cooldown)
        let inLyingZone = (headPose.profile == .bed
                           || sustainedPosture == "lying_side"
                           || sustainedPosture == "lying_back"
                           || pitchDeg > 45.0
                           || abs(rollDeg) > 55.0)
        bedRollFlipTimes.removeAll { now - $0 > 300.0 }
        if inLyingZone && !walking {
            let newSide: Int
            if rollDeg >= 45.0 {
                newSide = 1
            } else if rollDeg <= -45.0 {
                newSide = -1
            } else {
                newSide = 0
            }
            if newSide != 0 {
                if bedRollSide != 0 && newSide == -bedRollSide {
                    bedRollFlipTimes.append(now)
                    if bedRollFlipTimes.count >= 3 && now - lastBedTossingAt >= 900.0 {
                        lastBedTossingAt = now
                        bedRollFlipTimes.removeAll()
                        emit(["head": ["micro_motion": "bed_tossing"]])
                    }
                }
                bedRollSide = newSide
            }
        } else if walking {
            bedRollSide = 0
            bedRollFlipTimes.removeAll()
        }

        // 2. chair_lean_back: desk mode (or >=20m level/head-down work), pitch rises within 2s to >= +25° and holds >= 4s (10m cooldown)
        if !walking && abs(rollDeg) < 40.0 && pitchDeg <= 15.0 {
            if deskWorkSince == nil { deskWorkSince = now }
        } else if walking || abs(rollDeg) >= 50.0 {
            deskWorkSince = nil
        }
        recentPitchSamples.append((now, pitchDeg))
        recentPitchSamples.removeAll { now - $0.t > 2.5 }

        let deskEligible = headPose.profile == .desk || (deskWorkSince != nil && now - deskWorkSince! >= 1200.0)
        if deskEligible && !walking && abs(rollDeg) < 40.0 && pitchDeg >= 25.0 {
            if leanBackHoldSince == nil {
                let roseQuickly = recentPitchSamples.contains { now - $0.t <= 2.0 && $0.pitch <= 10.0 }
                if roseQuickly {
                    leanBackHoldSince = now
                }
            } else if rotMag < 1.2 && now - leanBackHoldSince! >= 4.0 && now - lastChairLeanBackAt >= 600.0 {
                lastChairLeanBackAt = now
                leanBackHoldSince = nil
                emit(["head": ["micro_motion": "chair_lean_back"]])
            }
        } else if pitchDeg < 22.0 || walking || abs(rollDeg) >= 45.0 {
            leanBackHoldSince = nil
        }

        // 3. desk_head_rest: desk mode, pitch < -55° and near-stationary >= 30s (15m cooldown)
        if headPose.profile == .desk && !walking && pitchDeg < -55.0 && rotMag < 0.25 {
            if deskRestSince == nil { deskRestSince = now }
            if now - deskRestSince! >= 30.0 && now - lastDeskHeadRestAt >= 900.0 {
                lastDeskHeadRestAt = now
                deskRestSince = nil
                emit(["head": ["micro_motion": "desk_head_rest"]])
            }
        } else {
            deskRestSince = nil
        }

        // 4. rhythmic_bob: audio active, gentle 0.8-2.4 Hz oscillation >= 8s, non-walking (15m cooldown)
        let audioActive = (headPose.isAudioActive
                           || AVAudioSession.sharedInstance().isOtherAudioPlaying
                           || (PhoneAudio.shared.mode != nil && PhoneAudio.shared.mode != .stay))
        guard audioActive && !walking else {
            bobStartAt = nil
            bobHalfCycles = 0
            bobLastSign = 0
            return
        }
        let dominantVal: Double
        if abs(rot.x) >= abs(rot.y) && abs(rot.x) >= abs(rot.z) {
            dominantVal = rot.x
        } else if abs(rot.z) >= abs(rot.y) {
            dominantVal = rot.z
        } else {
            dominantVal = rot.y
        }
        let absVal = abs(dominantVal)
        if absVal > 1.35 || (bobLastPeakAt > 0 && now - bobLastPeakAt > 1.2) {
            bobStartAt = nil
            bobHalfCycles = 0
            bobLastSign = 0
        } else if (0.18...1.25).contains(absVal) {
            let sign = dominantVal > 0 ? 1 : -1
            if bobLastSign == -sign {
                let dt = now - bobLastPeakAt
                if (0.20...0.65).contains(dt) {
                    if bobStartAt == nil { bobStartAt = bobLastPeakAt }
                    bobHalfCycles += 1
                    bobLastSign = sign
                    bobLastPeakAt = now
                    if bobHalfCycles >= 12, let startAt = bobStartAt,
                       now - startAt >= 8.0, now - lastRhythmicBobAt >= 900.0 {
                        lastRhythmicBobAt = now
                        bobStartAt = nil
                        bobHalfCycles = 0
                        bobLastSign = 0
                        emit(["head": ["micro_motion": "rhythmic_bob"]])
                    }
                } else if dt > 0.65 {
                    bobStartAt = now
                    bobHalfCycles = 0
                    bobLastSign = sign
                    bobLastPeakAt = now
                }
            } else if bobLastSign == 0 {
                bobLastSign = sign
                bobLastPeakAt = now
            }
        }
    }

    // MARK: - Device State & Network (Event-Driven)

    private func startDeviceAndNetwork() {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        device.beginGeneratingDeviceOrientationNotifications()

        charging = Self.isCharging(device.batteryState)
        chargingSince = charging ? Date() : nil
        locked = !UIApplication.shared.isProtectedDataAvailable
        faceDown = device.orientation == .faceDown
        bedtimeSettled = false
        earbudsConnected = PhoneAudio.shared.stereoHeadphones
        lastEarbudChannelCount = Self.currentBluetoothChannelCount()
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
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            self?.audioRouteChanged(note)
        })
        observers.append(center.addObserver(forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.brightnessChanged()
        })

        evaluateBedtimeTimer()
        if !locked {
            startPhoneAboveFaceMonitor()
        }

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
        stopPhoneAboveFaceMonitor()
        bedtimeWork?.cancel()
        bedtimeWork = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetKind = nil
        lastNetConstrained = nil
        chargingSince = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        bedtimeSettled = false
    }

    private func startPhoneAboveFaceMonitor() {
        guard deviceEnabled, !locked, phoneAttitudeMotion.isDeviceMotionAvailable else { return }
        guard !phoneAttitudeMotion.isDeviceMotionActive else { return }
        phoneAboveFaceSince = nil
        phoneAttitudeMotion.deviceMotionUpdateInterval = 0.5
        phoneAttitudeMotion.startDeviceMotionUpdates(to: motionQueue) { [weak self] sample, _ in
            guard let self, let sample else { return }
            DispatchQueue.main.async { [weak self] in
                self?.handlePhoneAttitudeSample(sample)
            }
        }
    }

    private func stopPhoneAboveFaceMonitor() {
        if phoneAttitudeMotion.isDeviceMotionActive {
            phoneAttitudeMotion.stopDeviceMotionUpdates()
        }
        phoneAboveFaceSince = nil
    }

    private func handlePhoneAttitudeSample(_ sample: CMDeviceMotion) {
        guard deviceEnabled, !locked else {
            stopPhoneAboveFaceMonitor()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let gz = sample.gravity.z
        let ua = sample.userAcceleration
        let rr = sample.rotationRate
        let accMag = sqrt(ua.x * ua.x + ua.y * ua.y + ua.z * ua.z)
        let rotMag = sqrt(rr.x * rr.x + rr.y * rr.y + rr.z * rr.z)
        if accMag > 0.008 || rotMag > 0.03 {
            lastPhoneMicroMoveAt = now
        }
        if gz > 0.65 {
            if phoneAboveFaceSince == nil {
                if now - lastPhoneMicroMoveAt <= 6.0 {
                    phoneAboveFaceSince = now
                }
            } else if now - lastPhoneMicroMoveAt > 8.0 {
                phoneAboveFaceSince = nil
            } else if now - phoneAboveFaceSince! >= 25.0 && now - lastPhoneAboveFaceAt >= 1200.0 {
                lastPhoneAboveFaceAt = now
                phoneAboveFaceSince = nil
                emit(["device": ["phone_above_face": true]])
            }
        } else {
            phoneAboveFaceSince = nil
        }
    }

    private func brightnessChanged() {
        guard deviceEnabled, !locked, Self.isNightScreenWindow() else { return }
        if UIScreen.main.brightness < 0.08 {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastDarkRoomScreenAt >= 1800.0 else { return }
            lastDarkRoomScreenAt = now
            emit(["device": ["dark_room_screen": true]])
        }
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
        let nowDate = Date()
        var extra: [String: Any] = [:]
        if nowCharging {
            chargingSince = nowDate
            if Self.isBedtimePlugWindow(nowDate) {
                extra["charger_event"] = "plugged_bedtime"
            }
        } else {
            if let since = chargingSince,
               nowDate.timeIntervalSince(since) >= 7200.0,
               Self.isMorningUnplugWindow(nowDate) {
                extra["charger_event"] = "unplugged_morning"
            }
            chargingSince = nil
        }
        charging = nowCharging
        if !charging && bedtimeSettled { bedtimeSettled = false }
        evaluateBedtimeTimer()
        emitDeviceSnapshot(extra: extra)
    }

    private func audioRouteChanged(_ note: Notification) {
        guard deviceEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let nowStereo = PhoneAudio.shared.stereoHeadphones
        let nowBT = PhoneAudio.shared.hasBluetoothHeadphones
        let nowChannels = Self.currentBluetoothChannelCount()
        let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        let wasConnected = earbudsConnected
        let prevChannels = lastEarbudChannelCount
        earbudsConnected = nowStereo
        lastEarbudChannelCount = nowChannels

        if nowStereo && !wasConnected {
            if now - lastEarbudReportAt >= 3.0 {
                lastEarbudReportAt = now
                emit(["device": ["earbud_connected": true]])
            }
            return
        }

        // Objective dual->single earbud removal cue (never hardcodes social/context interpretation)
        let droppedToSingle = nowBT && (
            (wasConnected && !nowStereo)
            || (prevChannels >= 2 && nowChannels == 1)
            || (wasConnected && reason == .oldDeviceUnavailable)
        )
        if droppedToSingle && now - lastSingleEarbudOffAt >= 60.0 {
            lastSingleEarbudOffAt = now
            emit(["device": ["single_earbud_off": true]])
        }
    }

    private func lockChanged(isLocked: Bool) {
        guard deviceEnabled, isLocked != locked else { return }
        let wasLocked = locked
        locked = isLocked
        if isLocked {
            stopPhoneAboveFaceMonitor()
        } else {
            startPhoneAboveFaceMonitor()
        }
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
        if wasLocked && !isLocked && Self.isNightScreenWindow()
            && UIScreen.main.brightness < 0.08
            && now - lastDarkRoomScreenAt >= 1800.0 {
            lastDarkRoomScreenAt = now
            extra["dark_room_screen"] = true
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

    private static func currentBluetoothChannelCount() -> Int {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        var maxChannels = 0
        for output in outputs {
            if output.portType == .bluetoothA2DP || output.portType == .bluetoothHFP || output.portType == .bluetoothLE {
                let count = output.channels?.count ?? 0
                if count > maxChannels { maxChannels = count }
            }
        }
        return maxChannels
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

    private static func isNightScreenWindow(_ date: Date = Date()) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= 22 || hour < 6
    }

    private static func isBedtimePlugWindow(_ date: Date = Date()) -> Bool {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return mins >= 22 * 60 + 30 || mins <= 4 * 60 + 30
    }

    private static func isMorningUnplugWindow(_ date: Date = Date()) -> Bool {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return mins >= 6 * 60 && mins <= 11 * 60 + 30
    }

    /// Safely probes Focus/Do-Not-Disturb status without requiring a restricted entitlement on sideloaded builds.
    private static func probeFocusActive() -> Bool? {
        guard INFocusStatusCenter.default.authorizationStatus == .authorized else { return nil }
        return INFocusStatusCenter.default.focusStatus.isFocused
    }
}
