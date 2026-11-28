import AVFoundation

/// All graph and session changes run on the main queue; only the current owner can configure the hardware.
final class PhoneAudio {
    static let shared = PhoneAudio()
    enum Mode { case stay, message, bedtime, call, record, bedRecord, relay }
    let engine = AVAudioEngine()
    let session = AVAudioSession.sharedInstance()
    private(set) var mode: Mode?
    var beforeRecording: () throws -> (Mode, () -> Void) = { (.record, {}) }
    private var stayWanted = false
    private var silent: AVAudioSourceNode?

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) {
            [weak self] _ in DispatchQueue.main.async { self?.resumeStay() }
        }
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
            [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.ended.rawValue { self?.resumeStay() }
        }
    }

    private func resumeStay() {
        guard mode == .stay, !engine.isRunning else { return }
        try? session.setActive(true)
        try? engine.start()
    }

    var stereoHeadphones: Bool {
        session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP }
    }

    func claim(_ mode: Mode) throws {
        if self.mode == .stay { stopStay() }
        guard self.mode == nil else { throw MicEncoder.Problem(errorDescription: "另一项声音正在使用中") }
        switch mode {
        case .call, .record:
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        case .bedRecord:
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP])
        default:
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        if mode == .relay {
            try session.setPreferredIOBufferDuration(0.005)
            if #available(iOS 18.0, *) {
                try session.setIntendedSpatialExperience(.bypassed)
            }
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
        if on { startStay() } else if mode == .stay { stopStay() }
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
        release(.stay)
    }
}
