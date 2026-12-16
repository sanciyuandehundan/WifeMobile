import AVFoundation

/// 统一管理 iOS 音频会话与后台静音保活（均在主队列串行切换，杜绝多处争抢硬件会话）。
final class PhoneAudio {
    static let shared = PhoneAudio()
    enum Mode { case stay, message, bedtime, call, record, bedRecord, relay }
    let engine = AVAudioEngine()
    let session = AVAudioSession.sharedInstance()
    private(set) var mode: Mode?
    var beforeRecording: (_ voiceprint: Bool) throws -> (Mode, () -> Void) = { _ in (.record, {}) }
    private var stayWanted = false
    private var silent: AVAudioSourceNode?

    private init() {
        let center = NotificationCenter.default
        _ = center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) {
            [weak self] _ in DispatchQueue.main.async { self?.resumeStay() }
        }
        _ = center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
            [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.ended.rawValue {
                self?.resumeStay(retryOnFail: true)
            }
        }
        _ = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) {
            [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                DispatchQueue.main.async { self?.resumeStay() }
            }
        }
        _ = center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) {
            [weak self] _ in
            guard let self else { return }
            self.silent = nil
            self.mode = nil
            self.startStay()
        }
    }

    private func resumeStay(retryOnFail: Bool = false) {
        guard stayWanted else { return }
        if mode == nil {
            startStay()
            return
        }
        guard mode == .stay, !engine.isRunning else { return }
        do {
            try session.setActive(true)
            try engine.start()
        } catch {
            if retryOnFail {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.resumeStay(retryOnFail: false)
                }
            }
        }
    }

    var stereoHeadphones: Bool {
        session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP }
    }

    var hasBluetoothHeadphones: Bool {
        session.currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }
    }

    func claim(_ mode: Mode) throws {
        if self.mode == .stay { stopStay() }
        guard self.mode == nil else { throw MicEncoder.Problem(errorDescription: "另一项声音正在使用中") }
        switch mode {
        case .call, .record:
            if #available(iOS 26.0, *) {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
            } else {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            }
        case .bedRecord:
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP])
        default:
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        if mode == .relay {
            try session.setPreferredIOBufferDuration(0.005)
        }
        try session.setActive(true)
        self.mode = mode
        if mode == .bedRecord {
            do {
                try session.setPreferredInput(session.availableInputs?.first { $0.portType == .builtInMic })
                let route = session.currentRoute
                guard route.inputs.contains(where: { $0.portType == .builtInMic }),
                      !route.outputs.contains(where: { $0.portType == .bluetoothHFP }) else {
                    throw MicEncoder.Problem(errorDescription: "没能切到手机内置麦克风")
                }
            } catch {
                release(mode)
                throw error
            }
        }
    }

    func release(_ mode: Mode) {
        guard self.mode == mode else { return }
        engine.stop()
        if mode == .call || mode == .record { try? engine.inputNode.setVoiceProcessingEnabled(false) }
        engine.mainMixerNode.outputVolume = 1
        self.mode = nil
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if mode != .stay { startStay() }
    }

    func stay(_ on: Bool) {
        stayWanted = on
        if on {
            if mode == .stay { resumeStay() } else { startStay() }
        } else if mode == .stay {
            stopStay()
        }
    }

    private func startStay() {
        guard stayWanted, mode == nil else { return }
        do {
            try claim(.stay)
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
            let source = AVAudioSourceNode(format: format) { silence, _, _, buffers in
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                silence.pointee = ObjCBool(true)
                return noErr
            }
            silent = source
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            try engine.start()
        } catch {
            stopStay()
        }
    }

    private func stopStay() {
        engine.stop()
        if let silent { engine.detach(silent) }
        silent = nil
        if mode == .stay {
            mode = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
