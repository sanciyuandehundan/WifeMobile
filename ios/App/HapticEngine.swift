import AVFoundation
import CoreHaptics
import UIKit

/// CoreHaptics continuous waveform synthesizer: heartbeat, caress, kiss_tap, rhythm, nudge, and stop.
final class HapticEngine {
    private let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private var engine: CHHapticEngine?
    private var player: CHHapticPatternPlayer?
    private var needsStart = true
    private var observers: [NSObjectProtocol] = []

    init() {
        guard supported else { return }
        setupEngine()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.needsStart = true
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stop()
            self?.needsStart = true
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.began.rawValue {
                self?.stop()
                self?.needsStart = true
            } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                self?.needsStart = true
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        stop()
        engine?.stop(completionHandler: nil)
    }

    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }

    func play(pattern name: String, intensity: Float = 0.6, sharpness: Float = 0.35, bpm: Double? = nil, durationMs: Int? = nil) {
        let kind = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if kind == "stop" { stop(); return }
        guard supported, ensureStarted(), let engine else { return }
        let amp = max(0.05, min(1.0, intensity))
        let sharp = max(0.0, min(1.0, sharpness))
        guard let pattern = buildPattern(kind: kind, intensity: amp, sharpness: sharp, bpm: bpm, durationMs: durationMs) else { return }
        stop()
        do {
            let newPlayer = try engine.makePlayer(with: pattern)
            try newPlayer.start(atTime: CHHapticTimeImmediate)
            player = newPlayer
        } catch {
            needsStart = true
        }
    }

    private func setupEngine() {
        guard let newEngine = try? CHHapticEngine() else { return }
        newEngine.playsHapticsOnly = true
        newEngine.isAutoShutdownEnabled = true
        newEngine.stoppedHandler = { [weak self] _ in self?.needsStart = true }
        newEngine.resetHandler = { [weak self] in
            self?.needsStart = true
            _ = self?.ensureStarted()
        }
        engine = newEngine
        needsStart = true
    }

    private func ensureStarted() -> Bool {
        guard supported else { return false }
        if engine == nil { setupEngine() }
        guard let engine else { return false }
        if !needsStart { return true }
        do {
            try engine.start()
            needsStart = false
            return true
        } catch {
            needsStart = true
            return false
        }
    }

    private func buildPattern(kind: String, intensity: Float, sharpness: Float, bpm: Double?, durationMs: Int?) -> CHHapticPattern? {
        var events: [CHHapticEvent] = []
        var curves: [CHHapticParameterCurve] = []

        switch kind {
        case "heartbeat":
            let rate = max(40.0, min(180.0, bpm ?? 72.0))
            let period = 60.0 / rate
            let total = max(period, min(12.0, Double(durationMs ?? Int(period * 2000)) / 1000.0))
            let gap = min(0.24, period * 0.28)
            var t = 0.0
            while t < total - 0.05 {
                events.append(CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: min(sharpness, 0.22)),
                    ],
                    relativeTime: t, duration: 0.11))
                events.append(CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.85),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.15),
                    ],
                    relativeTime: t))
                if t + gap < total {
                    events.append(CHHapticEvent(
                        eventType: .hapticContinuous,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.65),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: min(sharpness, 0.18)),
                        ],
                        relativeTime: t + gap, duration: 0.09))
                }
                t += period
            }

        case "caress":
            let total = max(0.6, min(10.0, Double(durationMs ?? 1800) / 1000.0))
            let softSharp = min(sharpness, 0.20)
            events.append(CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: softSharp),
                ],
                relativeTime: 0, duration: total))
            curves.append(CHHapticParameterCurve(
                parameterID: .hapticIntensityControl,
                controlPoints: [
                    .init(relativeTime: 0, value: 0.05),
                    .init(relativeTime: total * 0.25, value: intensity * 0.85),
                    .init(relativeTime: total * 0.55, value: intensity),
                    .init(relativeTime: total * 0.82, value: intensity * 0.65),
                    .init(relativeTime: total, value: 0.0),
                ],
                relativeTime: 0))
            curves.append(CHHapticParameterCurve(
                parameterID: .hapticSharpnessControl,
                controlPoints: [
                    .init(relativeTime: 0, value: 0.08),
                    .init(relativeTime: total * 0.5, value: softSharp),
                    .init(relativeTime: total, value: 0.06),
                ],
                relativeTime: 0))

        case "kiss_tap":
            events.append(CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.72),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: min(sharpness, 0.30)),
                ],
                relativeTime: 0))
            events.append(CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.30),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.12),
                ],
                relativeTime: 0.01, duration: 0.06))

        case "rhythm":
            let rate = max(30.0, min(160.0, bpm ?? 66.0))
            let period = 60.0 / rate
            let total = max(period * 2, min(12.0, Double(durationMs ?? 3200) / 1000.0))
            let pulseLen = max(0.12, period * 0.65)
            var t = 0.0
            while t < total - 0.05 {
                let progress = Float(min(1.0, t / total))
                let level = intensity * (0.35 + 0.65 * progress)
                let dur = min(pulseLen, total - t)
                events.append(CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: level),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: min(sharpness, 0.35)),
                    ],
                    relativeTime: t, duration: dur))
                t += period
            }
            curves.append(CHHapticParameterCurve(
                parameterID: .hapticIntensityControl,
                controlPoints: [
                    .init(relativeTime: 0, value: 0.45),
                    .init(relativeTime: total * 0.5, value: 0.8),
                    .init(relativeTime: total * 0.88, value: 1.0),
                    .init(relativeTime: total, value: 0.0),
                ],
                relativeTime: 0))

        case "nudge":
            events.append(CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.85),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: max(0.25, min(sharpness, 0.55))),
                ],
                relativeTime: 0))
            events.append(CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.45),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.25),
                ],
                relativeTime: 0.11))

        default:
            return nil
        }

        return try? CHHapticPattern(events: events, parameterCurves: curves)
    }
}
