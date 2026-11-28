import AVFoundation
import Copus
import WifeLink

/// The iPhone as his microphone and her speaker during a call (protocol.md 声音的编码). Voice processing (iOS's echo
/// canceller) keeps her voice from the speaker out of the microphone.
final class Voice {
    private let session: Session
    private let playbackOnly: Bool
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private let herFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private let mic: MicEncoder?
    private let decoder: OpaquePointer
    private let lock = NSLock()
    private var frames: [Int: Data] = [:]
    private var next = -1
    private var lastSeq = 0
    private var firstAt = Date()
    private var running = false
    private var missing = 0
    private var decoded = [Float](repeating: 0, count: 2 * 5760)
    private var decodedCount = 0
    private var decodedAt = 0
    var speaker = true { didSet { route() } }
    var muted = false { didSet { if running { engine.mainMixerNode.outputVolume = muted ? 0 : 1 } } }

    init(session: Session, playbackOnly: Bool = false) {
        self.session = session
        self.playbackOnly = playbackOnly
        mic = playbackOnly ? nil : MicEncoder()
        var error: Int32 = 0
        decoder = opus_decoder_create(48000, 2, &error)!
    }

    deinit { opus_decoder_destroy(decoder) }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        if playbackOnly {
            try activatePlayback()
        } else {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true)
            route()
            try engine.inputNode.setVoiceProcessingEnabled(true)
            try listen()
        }
        // iOS asks for her voice as fast as it plays: nothing to pace or wait for, and it carries on after a restart
        let source = AVAudioSourceNode(format: herFormat) { [weak self] silence, _, count, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            let right = buffers[1].mData!.assumingMemoryBound(to: Float.self)
            silence.pointee = ObjCBool((self?.fill(left, right, Int(count)) ?? 0) == 0)
            return noErr
        }
        self.source = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: herFormat)
        // iOS stops the engine whenever the audio setup changes (loudspeaker on or off, a headset plugged in):
        // start it again. On his first iPhone call it stopped right away and both ways went silent.
        changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                         queue: nil) { [weak self] _ in self?.changed() }
        if playbackOnly {
            interruptions = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                object: session, queue: .main) { [weak self] note in
                    let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    if type == AVAudioSession.InterruptionType.began.rawValue {
                        self?.interrupted = true
                    } else if type == AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        self?.interrupted = false
                        if self?.paused == false { self?.resumePlayback() }
                    }
                }
        }
        engine.mainMixerNode.outputVolume = muted ? 0 : 1
        engine.prepare()
        try engine.start()
        running = true
    }

    private var changes: NSObjectProtocol?
    private var interruptions: NSObjectProtocol?
    private var interrupted = false
    private var paused = false
    private let setup = DispatchQueue(label: "wife.voice")

    /// Taps the microphone in whatever format it has now (a Bluetooth headset records at a different rate).
    private func listen() throws {
        engine.inputNode.removeTap(onBus: 0)
        let input = engine.inputNode.outputFormat(forBus: 0)
        try mic?.reset(input)
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in self?.heardHim(buffer) }
    }

    private func changed() {
        setup.async { [weak self] in                     // not inside the notification: tearing down there can deadlock
            guard let self, self.running else { return }
            if !self.playbackOnly { try? self.listen() }
            self.resume()
        }
    }

    private func resume() {
        guard running, !paused, !interrupted, !engine.isRunning else { return }
        try? engine.start()
    }

    func stop() {
        running = false
        if let changes { NotificationCenter.default.removeObserver(changes) }
        if let interruptions { NotificationCenter.default.removeObserver(interruptions) }
        if !playbackOnly { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func activatePlayback() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, options: [.mixWithOthers])
        try audio.setActive(true)
    }

    func pausePlayback() {
        paused = true
        engine.pause()
    }

    func resumePlayback() {
        guard running, !interrupted else { return }
        paused = false
        try? activatePlayback()
        resume()
    }

    /// A headset when there is one, else the loudspeaker or the earpiece as he chose.
    private func route() {
        let session = AVAudioSession.sharedInstance()
        let headset = session.currentRoute.outputs.contains {
            [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio].contains($0.portType) }
        try? session.overrideOutputAudioPort(speaker && !headset ? .speaker : .none)
        resume()
    }

    // ── his microphone: 16 kHz, 20 ms frames ──

    private func heardHim(_ buffer: AVAudioPCMBuffer) {
        guard !session.closed, let mic else { return }
        for frame in mic.encode(buffer) {
            session.sendAudio(frame)
        }
    }

    // ── her voice: 48 kHz frames through a small jitter buffer ──

    func heard(_ seq: Int, _ frame: Data) {
        lock.lock()
        defer { lock.unlock() }
        if next >= 0, (seq - next) & 0xFFFF >= 0x8000 { return }          // too late
        if frames.count >= 32 { frames.removeAll(keepingCapacity: true) }
        if frames.isEmpty { firstAt = Date() }
        lastSeq = seq
        frames[seq] = frame
    }

    /// On the audio thread: as much of her voice as iOS asks for, or 0 while she is quiet.
    private func fill(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) -> Int {
        var done = 0
        while done < count {
            if decodedAt == decodedCount, !decodeNext() { break }
            let take = min(count - done, decodedCount - decodedAt)
            for i in 0..<take {
                left[done + i] = decoded[2 * (decodedAt + i)]
                right[done + i] = decoded[2 * (decodedAt + i) + 1]
            }
            done += take
            decodedAt += take
        }
        left.advanced(by: done).update(repeating: 0, count: count - done)
        right.advanced(by: done).update(repeating: 0, count: count - done)
        return done
    }

    private func decodeNext() -> Bool {
        lock.lock()
        if next < 0 {                                   // between sentences: wait for 80 ms of the next one
            guard frames.count >= 4 || (!frames.isEmpty && Date().timeIntervalSince(firstAt) > 0.1) else {
                lock.unlock()
                return false
            }
            let newest = lastSeq
            next = frames.keys.max { (newest - $0) & 0xFFFF < (newest - $1) & 0xFFFF }!   // the oldest one waiting
        }
        if frames.count > 12 {                          // fell behind: skip ahead to 80 ms of buffer
            while frames.count > 4 {
                frames.removeValue(forKey: next)
                next = (next + 1) & 0xFFFF
            }
        }
        let packet = frames.removeValue(forKey: next)
        if packet == nil {
            missing += 1
            if missing > 3 {                            // she finished the sentence
                next = -1
                missing = 0
                lock.unlock()
                return false
            }
        } else {
            missing = 0
        }
        next = (next + 1) & 0xFFFF
        lock.unlock()
        let n = decoded.withUnsafeMutableBufferPointer { pcm -> Int32 in
            guard let packet else { return opus_decode_float(decoder, nil, 0, pcm.baseAddress!, 960, 0) }
            return packet.withUnsafeBytes {
                opus_decode_float(decoder, $0.bindMemory(to: UInt8.self).baseAddress, Int32(packet.count),
                                  pcm.baseAddress!, Int32(pcm.count / 2), 0)
            }
        }
        decodedCount = max(0, Int(n))
        decodedAt = 0
        return decodedCount > 0
    }
}
