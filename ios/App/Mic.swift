import Combine
import AVFoundation
import Copus

/// 16 kHz 单声道 20 ms 帧 Opus 麦克风编码器（protocol.md 声音编码）。
final class MicEncoder {
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private let encoder: OpaquePointer
    private var converter: AVAudioConverter?
    private var pending: [Int16] = []
    private(set) var level: Float = 0

    struct Problem: LocalizedError {
        let errorDescription: String?
    }

    init() {
        var error: Int32 = 0
        encoder = opus_encoder_create(16000, 1, OPUS_APPLICATION_VOIP, &error)!
    }

    deinit { opus_encoder_destroy(encoder) }

    func reset(_ input: AVAudioFormat) throws {
        guard input.sampleRate > 0, let converter = AVAudioConverter(from: input, to: format) else {
            throw Problem(errorDescription: "麦克风的格式转不过来（\(input)）")
        }
        self.converter = converter
        pending = []
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        guard let converter else { return [] }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return [] }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        let samples = UnsafeBufferPointer(start: out.int16ChannelData![0], count: Int(out.frameLength))
        if !samples.isEmpty {
            level = min(1, sqrt(samples.reduce(Float(0)) { $0 + Float($1) * Float($1) } / Float(samples.count)) / 6000)
        }
        pending += samples
        var frames: [Data] = []
        var packet = [UInt8](repeating: 0, count: 1500)
        while pending.count >= 320 {
            let n = pending.withUnsafeBufferPointer { opus_encode(encoder, $0.baseAddress!, 320, &packet, 1500) }
            if n > 0 { frames.append(Data(packet[0..<Int(n)])) }
            pending.removeFirst(320)
        }
        return frames
    }
}

/// 录制语音消息或手机声纹样本；声纹录入模式（`voiceprint == true`）强制对齐通话的语音处理链路，确保宿主声纹核验特征一致。
final class Recorder: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var level: Float = 0
    @Published private(set) var started = Date()
    private let voiceprint: Bool
    private let audio = PhoneAudio.shared
    private var mode: PhoneAudio.Mode?
    private var resume: (() -> Void)?
    private let mic = MicEncoder()
    private var frames: [Data] = []
    private let lock = NSLock()

    init(voiceprint: Bool = false) {
        self.voiceprint = voiceprint
    }

    func start() throws {
        let (mode, resume) = try audio.beforeRecording(voiceprint)
        var started = false
        var claimed = false
        var tapped = false
        let engine = audio.engine
        defer {
            if !started {
                if tapped { engine.inputNode.removeTap(onBus: 0) }
                if claimed { audio.release(mode) }
                resume()
            }
        }
        try audio.claim(mode)
        claimed = true
        if mode == .record { try engine.inputNode.setVoiceProcessingEnabled(true) }
        _ = engine.mainMixerNode
        let input = engine.inputNode.outputFormat(forBus: 0)
        try mic.reset(input)
        lock.lock()
        frames = []
        lock.unlock()
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
            guard let self else { return }
            let made = self.mic.encode(buffer)
            self.lock.lock()
            self.frames += made
            self.lock.unlock()
            let level = self.mic.level
            DispatchQueue.main.async { self.level = level }
        }
        tapped = true
        engine.prepare()
        try engine.start()
        self.mode = mode
        self.resume = resume
        self.started = Date()
        started = true
        recording = true
    }

    func stop() -> (Data, Int) {
        if let mode {
            audio.engine.inputNode.removeTap(onBus: 0)
            audio.release(mode)
            self.mode = nil
            resume?()
            resume = nil
        }
        recording = false
        level = 0
        lock.lock()
        defer { lock.unlock() }
        let made = frames
        frames = []
        return (Recording.pack(made), made.count * 20)
    }
}

/// 语音消息播放器（他的录音 16 kHz 单声道，她的语音 48 kHz 双耳立体声）。
final class Player: ObservableObject {
    @Published private(set) var playing: String?
    var finished: () -> Void = {}
    private let audio = PhoneAudio.shared
    private var player: AVAudioPlayerNode?
    private var ownsSession = false

    func play(_ id: String, _ recording: Data, rate: Int32, channels: Int32 = 1, mix: AVAudioMixerNode?) {
        stop()
        let ch = channels == 2 ? 2 : 1
        let samples = Recording.decode(recording, rate: rate, channels: Int32(ch))
        let frameCount = samples.count / ch
        guard frameCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(ch)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else { return }
        ownsSession = mix == nil
        if ownsSession {
            do { try audio.claim(.message) } catch { return }
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        if ch == 2 {
            let left = channelData[0]
            let right = channelData[1]
            for i in 0..<frameCount {
                left[i] = Float(samples[i * 2]) / 32768
                right[i] = Float(samples[i * 2 + 1]) / 32768
            }
        } else {
            let out = channelData[0]
            for i in 0..<frameCount { out[i] = Float(samples[i]) / 32768 }
        }
        let player = AVAudioPlayerNode()
        audio.engine.attach(player)
        audio.engine.connect(player, to: mix ?? audio.engine.mainMixerNode, format: format)
        self.player = player
        playing = id
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak player] _ in
            DispatchQueue.main.async {
                if let self, self.player === player {
                    self.stop()
                    self.finished()
                }
            }
        }
        do {
            if ownsSession { audio.engine.prepare() }
            if ownsSession || !audio.engine.isRunning { try audio.engine.start() }
            guard audio.engine.isRunning else { stop(); return }
            player.play()
        } catch { stop() }
    }

    func stop() {
        guard let player else { return }
        self.player = nil
        playing = nil
        player.stop()
        if ownsSession { audio.engine.stop() }
        audio.engine.detach(player)
        if ownsSession { audio.release(.message) }
    }
}
