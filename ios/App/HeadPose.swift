import AVFoundation
import CoreMotion
import simd
import WifeLink

final class HeadPose {
    static let shared = HeadPose()

    enum Profile: String, CaseIterable { case desk = "桌前", bed = "床上" }

    var onMotionSample: ((CMDeviceMotion) -> Void)?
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
    var profile: Profile = .desk { didSet { load() } }
    private var anchor = WorldAnchor()

    var activeRoute: Int { route2Provider?.isTracking6DoF == true ? 2 : 1 }
    var hasRoomAnchor: Bool { anchor.roomWorldYaw != nil || route2Provider?.hasPersistedRoomAnchor == true }

    init() { load() }

    private var compassKey: String { "relayRoomWorldYaw-" + (profile == .desk ? "desk" : "bed") }

    private func load() {
        let saved = UserDefaults.standard.object(forKey: compassKey) as? NSNumber
        anchor = WorldAnchor(roomWorldYaw: saved?.floatValue)
        listenerPosition = .zero
        if saved != nil { requestCompassWindow(seconds: 4) }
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
            onMotionSample?(sample)
        }
    }

    func stop() {
        audioActive = false
        route2Provider?.stopAnchorSession()
        stopPhoneCompass()
        received = -100
        phoneYaw = nil
        phoneYawAt = -100
        compassReady = false
        tracking = false
        listenerPosition = .zero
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
            reading = WorldAnchor.audioQuaternion(x: Float(q.x), y: Float(q.y), z: Float(q.z), w: Float(q.w))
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
        listenerPosition = simd_mix(listenerPosition, targetPos, SIMD3<Float>(repeating: 0.18))
        node.listenerPosition = AVAudio3DPoint(x: listenerPosition.x, y: listenerPosition.y, z: listenerPosition.z)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        node.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: forward.x, y: forward.y, z: forward.z),
            up: AVAudio3DVector(x: up.x, y: up.y, z: up.z))
    }
}
