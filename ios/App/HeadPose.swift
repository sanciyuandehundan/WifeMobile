import AVFoundation
import CoreMotion
import simd
import WifeLink

final class HeadPose {
    static let shared = HeadPose()

    enum Profile: String, CaseIterable {
        case desk = "desk"
        case bed = "bed"

        var displayName: String {
            switch self {
            case .desk: return "坐姿基准"
            case .bed: return "躺姿基准"
            }
        }
    }
    enum FollowMode: String { case chase, stay }

    var onMotionSample: ((CMDeviceMotion) -> Void)?
    var onMovingAwayChanged: ((Bool, Float) -> Void)?
    /// 路线 2（ARKit 6DoF 房间世界锚点）可插拔提供者；默认 nil，保持路线 1（AirPods Pro 3 耳机陀螺仪 + iPhone 地磁）零相机开销运行。
    var route2Provider: SpatialWorldAnchorProvider?

    private let motion = CMHeadphoneMotionManager()
    private let phoneMotion = CMMotionManager()
    private let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var reading: simd_quatf?
    private var stamp: TimeInterval = -1
    private var received: TimeInterval = -100
    private var compassStopAt: TimeInterval = 0
    private var phoneYaw: Float?
    private var phoneYawAt: TimeInterval = -100
    private var audioActive = false
    private var gestureMonitoring = false
    private var gestureTimer: DispatchSourceTimer?
    private(set) var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private(set) var listenerPosition = SIMD3<Float>.zero
    private(set) var tracking = false
    private(set) var compassReady = false
    private(set) var followMode: FollowMode = .chase
    private(set) var isWalkingAway = false
    private(set) var estimatedWalkDistanceM: Float = 0
    private var gaitArmed = true
    private var lastStepPeakAt: TimeInterval = -100
    private var cadenceStepStreak = 0
    private var activityWalking = false
    private var walkStartedAt: TimeInterval = -100
    private var anchorLagOffset = SIMD3<Float>.zero
    private var springVelocity = SIMD3<Float>.zero
    private var lastPhysicsAt: TimeInterval = -100
    var profile: Profile = .desk { didSet { load() } }
    private var anchor = WorldAnchor()

    var activeRoute: Int { route2Provider?.isTracking6DoF == true ? 2 : 1 }
    var hasRoomAnchor: Bool { anchor.roomWorldYaw != nil || route2Provider?.hasPersistedRoomAnchor == true }
    var isAudioActive: Bool { audioActive }
    var isWalking: Bool { isWalkingAway || activityWalking }
    /// 相对正向锚点的水平偏航角（度）：向右看（+x）为正角度 `"right"`，向左看（-x）为负角度 `"left"`。
    var currentRelativeYawDegrees: Float? {
        let now = ProcessInfo.processInfo.systemUptime
        guard motion.isDeviceMotionAvailable, now - received < 0.40, let reading else {
            return nil
        }
        if let provider = route2Provider, provider.isTracking6DoF {
            return Self.relativeYawDegrees(from: orientation)
        }
        guard anchor.hasHeadOffset else { return nil }
        return Self.relativeYawDegrees(from: anchor.orientation(head: reading))
    }

    /// 将房间坐标系四元数换算为相对正前方（-Z）的水平偏航角（度，右正 +x / 左负 -x）。
    static func relativeYawDegrees(from oriented: simd_quatf) -> Float {
        let yawRad = WorldAnchor.wrapAngle(-WorldAnchor.horizontalYaw(oriented))
        return yawRad * 180.0 / .pi
    }

    init() { load() }

    private var compassKey: String { "relayRoomWorldYaw-" + profile.rawValue }

    private func load() {
        let saved = UserDefaults.standard.object(forKey: compassKey) as? NSNumber
        anchor = WorldAnchor(roomWorldYaw: saved?.floatValue)
        listenerPosition = .zero
        resetGaitAndLag()
        if saved != nil { requestCompassWindow(seconds: 4) }
    }

    private func resetGaitAndLag() {
        followMode = .chase
        isWalkingAway = false
        estimatedWalkDistanceM = 0
        gaitArmed = true
        lastStepPeakAt = -100
        cadenceStepStreak = 0
        activityWalking = false
        walkStartedAt = -100
        anchorLagOffset = .zero
        springVelocity = .zero
        lastPhysicsAt = -100
    }

    func setFollowMode(_ mode: String) {
        switch mode.lowercased() {
        case "stay":
            followMode = .stay
        case "chase":
            followMode = .chase
            isWalkingAway = false
        default:
            break
        }
    }

    /// 融合步数/活动状态（与耳机 1.5-2.2 Hz 步态互补）。
    func updateActivityState(isWalking: Bool, stepDelta: Int = 0) {
        let now = ProcessInfo.processInfo.systemUptime
        activityWalking = isWalking
        if stepDelta > 0 {
            estimatedWalkDistanceM = min(8.0, max(estimatedWalkDistanceM, Float(stepDelta) * 0.68))
        }
        if isWalking && !isWalkingAway {
            isWalkingAway = true
            walkStartedAt = now
            if estimatedWalkDistanceM < 1.2 { estimatedWalkDistanceM = 1.4 }
            onMovingAwayChanged?(true, estimatedWalkDistanceM)
        } else if !isWalking && isWalkingAway && now - lastStepPeakAt > 1.6 {
            isWalkingAway = false
            cadenceStepStreak = 0
            onMovingAwayChanged?(false, estimatedWalkDistanceM)
        }
    }

    /// 复用 CMHeadphoneMotionManager userAcceleration 的轻量 1.5-2.2 Hz（步幅周期 0.45-0.67s）步态检测（手机放桌上也生效）。
    private func processHeadphoneGait(_ sample: CMDeviceMotion, now: TimeInterval) {
        let gx = sample.gravity.x, gy = sample.gravity.y, gz = sample.gravity.z
        let gNorm = sqrt(gx * gx + gy * gy + gz * gz)
        let ax = sample.userAcceleration.x, ay = sample.userAcceleration.y, az = sample.userAcceleration.z
        let vertAcc: Double
        if gNorm > 0.2 {
            vertAcc = -(ax * gx + ay * gy + az * gz) / gNorm
        } else {
            vertAcc = sqrt(ax * ax + ay * ay + az * az)
        }

        if gaitArmed && vertAcc > 0.075 {
            gaitArmed = false
            let dt = now - lastStepPeakAt
            lastStepPeakAt = now
            if (0.45...0.67).contains(dt) {
                cadenceStepStreak += 1
                let threshold = activityWalking ? 1 : 2
                if cadenceStepStreak >= threshold {
                    if !isWalkingAway {
                        isWalkingAway = true
                        walkStartedAt = now
                        estimatedWalkDistanceM = max(estimatedWalkDistanceM, 1.35)
                    } else {
                        estimatedWalkDistanceM = min(8.0, estimatedWalkDistanceM + 0.68)
                    }
                    onMovingAwayChanged?(true, estimatedWalkDistanceM)
                }
            } else if dt > 0.67 {
                cadenceStepStreak = 1
            }
        } else if !gaitArmed && vertAcc < 0.02 {
            gaitArmed = true
        }

        if isWalkingAway && !activityWalking && now - lastStepPeakAt > 1.6 {
            isWalkingAway = false
            cadenceStepStreak = 0
            onMovingAwayChanged?(false, estimatedWalkDistanceM)
        }
    }

    func requestCompassWindow(seconds: TimeInterval = 4) {
        let now = ProcessInfo.processInfo.systemUptime
        compassStopAt = max(compassStopAt, now + seconds)
        startPhoneCompassIfNeeded()
    }

    private func startPhoneCompassIfNeeded() {
        guard phoneMotion.isDeviceMotionAvailable else { return }
        let frames = CMMotionManager.availableAttitudeReferenceFrames()
        guard frames.contains(.xMagneticNorthZVertical) else { return }
        if !phoneMotion.isDeviceMotionActive {
            phoneMotion.deviceMotionUpdateInterval = 1.0 / 20.0
            phoneMotion.startDeviceMotionUpdates(using: .xMagneticNorthZVertical)
        }
    }

    private func stopPhoneCompass() {
        if phoneMotion.isDeviceMotionActive { phoneMotion.stopDeviceMotionUpdates() }
        compassStopAt = 0
    }

    private func samplePhoneCompass(now: TimeInterval) {
        guard phoneMotion.isDeviceMotionActive else {
            compassReady = now - phoneYawAt < 3
            return
        }
        if let sample = phoneMotion.deviceMotion, sample.magneticField.accuracy != .uncalibrated {
            let q = sample.attitude.quaternion
            let quat = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
            if let yaw = WorldAnchor.phoneWorldYaw(quaternion: quat, gravityZ: Float(sample.gravity.z)) {
                phoneYaw = yaw
                phoneYawAt = now
            }
        }
        compassReady = now - phoneYawAt < 3
        if now >= compassStopAt {
            stopPhoneCompass()
        }
    }

    private func freshPhoneYaw(now: TimeInterval) -> Float? {
        now - phoneYawAt < 3 ? phoneYaw : nil
    }

    /// 锚定当前朝向与位置为真实房间正前方原点（路线 2 已挂载且追踪中时同步捕获 6DoF 房间原点，同时保留路线 1 地磁基准兜底）。
    func calibrate() -> Bool {
        let route2Captured = route2Provider?.isTracking6DoF == true ? (route2Provider?.captureRoomOrigin() ?? false) : false
        guard tracking, let reading else { return route2Captured }
        let now = ProcessInfo.processInfo.systemUptime
        requestCompassWindow(seconds: 3)
        samplePhoneCompass(now: now)
        let worldYaw = freshPhoneYaw(now: now)
        resetGaitAndLag()
        anchor.anchorRoom(headYaw: WorldAnchor.horizontalYaw(reading), phoneWorldYaw: worldYaw)
        if let saved = anchor.roomWorldYaw {
            UserDefaults.standard.set(saved, forKey: compassKey)
        }
        return true
    }

    /// 重新将耳机或设备对齐回已锚定的现实房间（优先尝试路线 2 重定位，否则走路线 1 手机罗盘对齐）。
    func alignToRoom() -> Bool {
        if let provider = route2Provider, provider.isTracking6DoF, provider.relocateToRoomOrigin() {
            return true
        }
        guard tracking, let reading else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        requestCompassWindow(seconds: 3)
        samplePhoneCompass(now: now)
        guard let worldYaw = freshPhoneYaw(now: now) else { return false }
        return anchor.alignToRoom(headYaw: WorldAnchor.horizontalYaw(reading), phoneWorldYaw: worldYaw)
    }

    func setGestureMonitoring(_ on: Bool) {
        guard on != gestureMonitoring else { return }
        gestureMonitoring = on
        if on {
            if !audioActive { startGestureTimer() }
        } else {
            stopGestureTimer()
            if !audioActive {
                motion.stopDeviceMotionUpdates()
                stamp = -1
                reading = nil
                received = -100
                anchor.resetHeadOffset()
            }
        }
    }

    private func ensureHeadphoneMotionStarted() -> Bool {
        let permission = CMHeadphoneMotionManager.authorizationStatus()
        guard permission != .denied && permission != .restricted, motion.isDeviceMotionAvailable else { return false }
        if !motion.isDeviceMotionActive {
            motion.startDeviceMotionUpdates()
        }
        return true
    }

    private func startGestureTimer() {
        guard gestureTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(15))
        timer.setEventHandler { [weak self] in self?.pollForGestures() }
        timer.resume()
        gestureTimer = timer
    }

    private func stopGestureTimer() {
        gestureTimer?.cancel()
        gestureTimer = nil
    }

    private func pollForGestures() {
        guard gestureMonitoring, !audioActive else { return }
        guard ensureHeadphoneMotionStarted() else { return }
        if let sample = motion.deviceMotion, sample.timestamp != stamp {
            stamp = sample.timestamp
            let now = ProcessInfo.processInfo.systemUptime
            received = now
            let q = sample.attitude.quaternion
            let audioQuat = WorldAnchor.audioQuaternion(x: Float(q.x), y: Float(q.y), z: Float(q.z), w: Float(q.w))
            reading = audioQuat
            if !anchor.hasHeadOffset {
                anchor.seedIfNeeded(headYaw: WorldAnchor.horizontalYaw(audioQuat), phoneWorldYaw: freshPhoneYaw(now: now))
            }
            processHeadphoneGait(sample, now: now)
            onMotionSample?(sample)
        }
    }

    func stop() {
        audioActive = false
        route2Provider?.stopAnchorSession()
        stopPhoneCompass()
        reading = nil
        received = -100
        phoneYaw = nil
        phoneYawAt = -100
        compassReady = false
        tracking = false
        listenerPosition = .zero
        resetGaitAndLag()
        anchor.resetHeadOffset()
        if gestureMonitoring {
            startGestureTimer()
        } else {
            motion.stopDeviceMotionUpdates()
            stamp = -1
        }
    }

    func update(_ node: AVAudioEnvironmentNode) {
        if !audioActive {
            audioActive = true
            stopGestureTimer()
        }
        let wasMotionActive = motion.isDeviceMotionActive
        if ensureHeadphoneMotionStarted(), !wasMotionActive, anchor.roomWorldYaw != nil {
            requestCompassWindow(seconds: 4)
        }
        let now = ProcessInfo.processInfo.systemUptime
        samplePhoneCompass(now: now)
        let wasTracking = tracking
        if let sample = motion.deviceMotion, sample.timestamp != stamp {
            stamp = sample.timestamp
            received = now
            let q = sample.attitude.quaternion
            let audioQuat = WorldAnchor.audioQuaternion(x: Float(q.x), y: Float(q.y), z: Float(q.z), w: Float(q.w))
            reading = audioQuat
            if !anchor.hasHeadOffset {
                if anchor.roomWorldYaw != nil && freshPhoneYaw(now: now) == nil && !phoneMotion.isDeviceMotionActive {
                    requestCompassWindow(seconds: 3)
                }
                anchor.seedIfNeeded(headYaw: WorldAnchor.horizontalYaw(audioQuat), phoneWorldYaw: freshPhoneYaw(now: now))
            }
            processHeadphoneGait(sample, now: now)
            onMotionSample?(sample)
        }
        let headsetTracking = motion.isDeviceMotionAvailable && now - received < 0.40
        if !headsetTracking && wasTracking {
            anchor.resetHeadOffset()
        }
        let target: simd_quatf
        let targetPos: SIMD3<Float>
        if let provider = route2Provider, provider.isTracking6DoF,
           let pose6 = provider.samplePose(headphoneAttitude: headsetTracking ? reading : nil) {
            tracking = true
            anchor.updatePosition(pose6.position)
            target = pose6.orientation
            targetPos = pose6.position
        } else if headsetTracking, let reading {
            tracking = true
            let headYaw = WorldAnchor.horizontalYaw(reading)
            if !anchor.hasHeadOffset {
                if anchor.roomWorldYaw != nil && freshPhoneYaw(now: now) == nil && !phoneMotion.isDeviceMotionActive {
                    requestCompassWindow(seconds: 3)
                }
                anchor.seedIfNeeded(headYaw: headYaw, phoneWorldYaw: freshPhoneYaw(now: now))
            }
            target = anchor.orientation(head: reading)
            targetPos = .zero
        } else {
            tracking = false
            target = identity
            targetPos = .zero
        }
        orientation = simd_slerp(orientation, target, 0.14)
        let dt: Float = lastPhysicsAt > 0 ? Float(min(0.1, max(0.004, now - lastPhysicsAt))) : 0.016
        lastPhysicsAt = now
        let fwd = orientation.act(SIMD3<Float>(0, 0, -1))
        let horiz = SIMD3<Float>(fwd.x, 0, fwd.z)
        let moveDir = simd_length_squared(horiz) > 1e-4 ? simd_normalize(horiz) : SIMD3<Float>(0, 0, -1)
        let inLagWindow = isWalkingAway && (now - walkStartedAt <= 1.6 || followMode == .stay)
        if inLagWindow {
            let cap: Float = followMode == .stay ? 6.0 : 2.2
            let mag = min(cap, max(simd_length(anchorLagOffset) + 1.15 * dt, estimatedWalkDistanceM * 0.65))
            anchorLagOffset = moveDir * mag
            springVelocity = .zero
        } else if followMode == .chase {
            // 临界阻尼弹簧平滑追随（约 1-2s 平滑追回身旁，零跳变）
            let omega: Float = 3.2
            let accel = -omega * omega * anchorLagOffset - 2.0 * omega * springVelocity
            springVelocity += accel * dt
            anchorLagOffset += springVelocity * dt
            if simd_length_squared(anchorLagOffset) < 1e-5 && simd_length_squared(springVelocity) < 1e-5 {
                anchorLagOffset = .zero
                springVelocity = .zero
                if !isWalkingAway { estimatedWalkDistanceM = 0 }
            }
        }
        let desiredPos = targetPos + anchorLagOffset
        listenerPosition = simd_mix(listenerPosition, desiredPos, SIMD3<Float>(repeating: 0.22))
        node.listenerPosition = AVAudio3DPoint(x: listenerPosition.x, y: listenerPosition.y, z: listenerPosition.z)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        node.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: forward.x, y: forward.y, z: forward.z),
            up: AVAudio3DVector(x: up.x, y: up.y, z: up.z))
    }
}
