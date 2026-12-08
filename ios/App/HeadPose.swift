import AVFoundation
import CoreMotion
import simd
import WifeLink

final class HeadPose {
    static let shared = HeadPose()

    enum Profile: String, CaseIterable { case desk = "桌前", bed = "床上" }

    var onMotionSample: ((CMDeviceMotion) -> Void)?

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
    private(set) var tracking = false
    private(set) var compassReady = false
    var profile: Profile = .desk { didSet { load() } }
    private var anchor = WorldAnchor()

    var hasRoomAnchor: Bool { anchor.roomWorldYaw != nil }

    init() { load() }

    private var compassKey: String { "relayRoomWorldYaw-" + (profile == .desk ? "desk" : "bed") }

    private func load() {
        let saved = UserDefaults.standard.object(forKey: compassKey) as? NSNumber
        anchor = WorldAnchor(roomWorldYaw: saved?.floatValue)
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

    /// Anchors the current facing direction as the real room's forward axis (persists magnetic-north reference).
    func calibrate() -> Bool {
        guard tracking, let reading else { return false }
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

    /// Re-aligns a drifted or reconnected headset to the anchored room using the phone's current magnetic heading.
    func alignToRoom() -> Bool {
        guard tracking, let reading else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        requestCompassWindow(seconds: 3)
        samplePhoneCompass(now: now)
        guard let worldYaw = freshPhoneYaw(now: now) else { return false }
        return anchor.alignToRoom(headYaw: WorldAnchor.horizontalYaw(reading), phoneWorldYaw: worldYaw)
    }

    /// Enables lightweight 10 Hz headphone motion polling for head gesture/posture detection when spatial audio relay is off.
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
        stopPhoneCompass()
        received = -100
        phoneYaw = nil
        phoneYawAt = -100
        compassReady = false
        tracking = false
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
        tracking = motion.isDeviceMotionAvailable && now - received < 0.40
        if !tracking && wasTracking {
            anchor.resetHeadOffset()
        }
        let target: simd_quatf
        if tracking, let reading {
            let headYaw = WorldAnchor.horizontalYaw(reading)
            if !anchor.hasHeadOffset {
                if anchor.roomWorldYaw != nil && freshPhoneYaw(now: now) == nil && !phoneMotion.isDeviceMotionActive {
                    requestCompassWindow(seconds: 3)
                }
                anchor.seedIfNeeded(headYaw: headYaw, phoneWorldYaw: freshPhoneYaw(now: now))
            }
            target = anchor.orientation(head: reading)
        } else {
            target = identity
        }
        orientation = simd_slerp(orientation, target, 0.14)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        node.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: forward.x, y: forward.y, z: forward.z),
            up: AVAudio3DVector(x: up.x, y: up.y, z: up.z))
    }
}
