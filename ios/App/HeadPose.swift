import AVFoundation
import CoreMotion
import simd

final class HeadPose {
    enum Profile: String, CaseIterable { case desk = "桌前", bed = "床上" }
    private let motion = CMHeadphoneMotionManager()
    private let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var reading: simd_quatf?
    private var stamp: TimeInterval = -1
    private var received: TimeInterval = -100
    private(set) var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private(set) var tracking = false
    var profile: Profile = .desk { didSet { load() } }
    private var zero: simd_quatf?

    init() { load() }

    private var key: String { "relayHeadZero-" + (profile == .desk ? "desk" : "bed") }

    private func load() {
        if let values = UserDefaults.standard.array(forKey: key) as? [NSNumber], values.count == 4 {
            zero = simd_quatf(vector: SIMD4(values[0].floatValue, values[1].floatValue,
                                            values[2].floatValue, values[3].floatValue))
        } else {
            zero = nil
        }
    }

    func calibrate() -> Bool {
        guard tracking, let reading else { return false }
        zero = reading
        UserDefaults.standard.set([reading.vector.x, reading.vector.y, reading.vector.z, reading.vector.w], forKey: key)
        return true
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        stamp = -1
        received = -100
        tracking = false
    }

    func update(_ node: AVAudioEnvironmentNode) {
        let permission = CMHeadphoneMotionManager.authorizationStatus()
        if permission != .denied && permission != .restricted,
           motion.isDeviceMotionAvailable && !motion.isDeviceMotionActive { motion.startDeviceMotionUpdates() }
        let now = ProcessInfo.processInfo.systemUptime
        if let sample = motion.deviceMotion, sample.timestamp != stamp {
            stamp = sample.timestamp
            received = now
            let q = sample.attitude.quaternion
            // Core Motion's z-up frame becomes the audio engine's y-up frame.
            reading = simd_quatf(ix: Float(q.x), iy: Float(q.z), iz: -Float(q.y), r: Float(q.w))
        }
        tracking = motion.isDeviceMotionAvailable && now - received < 0.40
        if tracking && zero == nil { zero = reading }
        let relative = (tracking ? reading : nil).flatMap { q in zero.map { $0.inverse * q } } ?? identity
        orientation = simd_slerp(orientation, relative, 0.14)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        node.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: forward.x, y: forward.y, z: forward.z),
            up: AVAudio3DVector(x: up.x, y: up.y, z: up.z))
    }
}
