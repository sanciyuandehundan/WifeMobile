import CoreMotion
import UIKit

/// Phone tactile input: proximity (near_ear / put_down), low-power double-tap on the casing, and UI pet/hold gestures.
final class TouchSensor {
    var onTouch: ((_ gesture: String, _ intensity: Double, _ durationMs: Int) -> Void)?

    private let motion = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "wife.touch"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private var proximityObserver: NSObjectProtocol?
    private var active = false
    private var wasNear = false
    private var nearSince: TimeInterval = 0
    private var lastMag: Double?
    private var firstTapAt: TimeInterval = 0
    private var lastSpikeAt: TimeInterval = 0
    private var lastDoubleTapAt: TimeInterval = 0

    deinit { setActive(false) }

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        UIDevice.current.isProximityMonitoringEnabled = on
        if on {
            wasNear = UIDevice.current.proximityState
            nearSince = ProcessInfo.processInfo.systemUptime
            proximityObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.proximityStateDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.proximityChanged()
            }
            startTapDetection()
        } else {
            if let observer = proximityObserver {
                NotificationCenter.default.removeObserver(observer)
                proximityObserver = nil
            }
            motion.stopAccelerometerUpdates()
            lastMag = nil
            firstTapAt = 0
        }
    }

    func reportGesture(_ gesture: String, intensity: Double = 0.7, durationMs: Int = 0) {
        let name = gesture.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let clamped = max(0.0, min(1.0, intensity))
        onTouch?(name, clamped, max(0, durationMs))
    }

    private func proximityChanged() {
        let near = UIDevice.current.proximityState
        let now = ProcessInfo.processInfo.systemUptime
        if near && !wasNear {
            wasNear = true
            nearSince = now
            onTouch?("near_ear", 1.0, 0)
        } else if !near && wasNear {
            wasNear = false
            let durationMs = max(0, Int((now - nearSince) * 1000))
            onTouch?("put_down", 1.0, durationMs)
        }
    }

    private func startTapDetection() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 1.0 / 30.0
        motion.startAccelerometerUpdates(to: queue) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            let mag = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            defer { self.lastMag = mag }
            guard let prev = self.lastMag else { return }
            let delta = abs(mag - prev)
            let now = ProcessInfo.processInfo.systemUptime
            guard delta > 0.65, now - self.lastSpikeAt >= 0.08 else { return }
            self.lastSpikeAt = now
            if self.firstTapAt > 0, (0.12...0.55).contains(now - self.firstTapAt) {
                let spanMs = Int((now - self.firstTapAt) * 1000)
                self.firstTapAt = 0
                guard now - self.lastDoubleTapAt >= 2.0 else { return }
                self.lastDoubleTapAt = now
                let intensity = min(1.0, max(0.3, delta / 1.5))
                DispatchQueue.main.async { [weak self] in
                    self?.onTouch?("double_tap", intensity, spanMs)
                }
            } else {
                self.firstTapAt = now
            }
        }
    }
}
