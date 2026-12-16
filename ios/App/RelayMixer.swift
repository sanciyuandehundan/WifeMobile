import AudioRing
import AVFoundation
import Copus
import simd
import WifeLink

private let sceneRate = 48000.0

/// Network input and timing live on the main queue. The realtime nodes read only C rings.
final class RelayMixer {
    private final class Lane {
        let ring: OpaquePointer
        let node: AVAudioSourceNode
        let format: AVAudioFormat
        let channels: Int32
        init(_ channels: Int32, buffer: UInt32, live: Bool = false) {
            self.channels = channels
            let ring = ring_create(48000, UInt32(channels), buffer)!
            self.ring = ring
            let format = AVAudioFormat(standardFormatWithSampleRate: sceneRate, channels: AVAudioChannelCount(channels))!
            self.format = format
            node = AVAudioSourceNode(format: format) { silence, _, frames, list in
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
                let right = channels == 2 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
                silence.pointee = ObjCBool(ring_read(ring, left, right, frames, live) == 0)
                return noErr
            }
        }
        deinit { ring_destroy(ring) }
    }

    private final class Stream {
        let lane: Lane
        let id: UInt64
        let base: UInt64
        let decoder: OpaquePointer?
        let frames: Int32
        var hasAudio = false
        var expected: UInt64 = 0
        var queued: [UInt64: Data] = [:]
        var gapAt: TimeInterval?
        var final: UInt64?
        var drainedAt: TimeInterval?
        var scripts: [(at: UInt64, script: RoomScript)] = []
        var palm = PalmFilter()
        var played: UInt64 { ring_position(lane.ring) >= base ? ring_position(lane.ring) - base : 0 }

        init(_ lane: Lane, id: UInt64, wifi: Bool, frames: Int32 = 480) {
            self.lane = lane
            self.id = id
            self.frames = frames
            base = ring_clear(lane.ring)
            var status: Int32 = 0
            decoder = wifi ? opus_decoder_create(48000, lane.channels, &status) : nil
        }

        deinit { if let decoder { opus_decoder_destroy(decoder) } }

        func write(_ data: Data?, live: Bool) -> Bool {
            var samples = [Float](repeating: 0, count: Int(frames * lane.channels))
            if let decoder {
                let count: Int32
                if let data {
                    count = data.withUnsafeBytes { bytes in
                        opus_decode_float(decoder, bytes.bindMemory(to: UInt8.self).baseAddress,
                                          Int32(data.count), &samples, frames, 0)
                    }
                } else {
                    count = opus_decode_float(decoder, nil, 0, &samples, frames, 0)
                }
                guard count == frames else { return false }
            } else if let data {
                guard data.count == samples.count * 2 else { return false }
                data.withUnsafeBytes { bytes in
                    for i in samples.indices {
                        samples[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                    }
                }
            }
            if lane.channels == 1, let sheet = scripts.last(where: { $0.at <= expected }) {
                let at = Int(Double(expected - sheet.at) * Double(sheet.script.rate) / sceneRate)
                relay_cup_ear(&palm, &samples, UInt32(frames), sheet.script.palmGain(at: at))
            }
            let written = ring_write(lane.ring, samples, UInt32(frames))
            if written && data != nil { hasAudio = true }
            return written || live
        }
    }

    private let audio = PhoneAudio.shared
    private let environment = AVAudioEnvironmentNode()
    private let mix = AVAudioMixerNode()
    private let media = Lane(2, buffer: 20, live: true)
    private let wife = Lane(1, buffer: 35)
    private let stereo = Lane(2, buffer: 35)
    private let bed = Lane(2, buffer: 40)
    private var streams: [RelayRecord.Track: Stream] = [:]
    private var early: [RelayRecord] = []
    private var canceled: [UInt64] = []
    private var heard: [UInt64] = []
    private var limiter: AVAudioUnit?
    let pose = HeadPose.shared
    private(set) var running = false
    var messageMix: AVAudioMixerNode? { running ? mix : nil }
    var hasLiveVoice: Bool { streams[.wife] != nil || streams[.wifeStereo] != nil }
    var report: (UInt64, UInt64, Bool, Bool) -> Void = { _, _, _, _ in }
    var mediaGain: Float = 0.8
    var wifeGain: Float = 0.8
    var bedGain: Float = 0.6
    var muted = false
    private var wifi = false
    private var mediaFrames: Int32 = 480
    private var gapWait = 0.0
    private var lastProgress = 0.0

    func start(_ effect: AVAudioUnit) throws {
        if running { return }
        try audio.claim(.relay)
        guard audio.stereoHeadphones else {
            audio.release(.relay)
            throw MicEncoder.Problem(errorDescription: "连上 AirPods 后会自动开始")
        }
        let engine = audio.engine
        limiter = effect
        environment.reverbParameters.enable = false
        environment.reverbParameters.level = 0.0
        environment.distanceAttenuationParameters.referenceDistance = 0.3
        environment.distanceAttenuationParameters.maximumDistance = 8
        engine.attach(environment)
        engine.attach(mix)
        engine.attach(effect)
        for lane in [media, wife, stereo, bed] {
            engine.attach(lane.node)
            let destination: AVAudioNode = lane === wife ? environment : mix
            engine.connect(lane.node, to: destination, format: lane.format)
            lane.node.volume = 0
        }
        wife.node.renderingAlgorithm = .HRTF
        wife.node.reverbBlend = 0.0
        wife.node.position = AVAudio3DPoint(x: 0.4, y: 0, z: -0.4)
        engine.connect(environment, to: mix, format: media.format)
        engine.connect(mix, to: effect, format: media.format)
        engine.connect(effect, to: engine.mainMixerNode, format: media.format)
        do {
            try engine.start()
            guard audio.stereoHeadphones else {
                throw MicEncoder.Problem(errorDescription: "AirPods 已断开")
            }
            running = true
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        pose.stop()
        guard let limiter else { return }
        running = false
        let engine = audio.engine
        engine.stop()
        reset(wifi: false)
        for node in [media.node, wife.node, stereo.node, bed.node] { engine.detach(node) }
        engine.detach(environment)
        engine.detach(mix)
        engine.detach(limiter)
        self.limiter = nil
        audio.release(.relay)
    }

    func reset(wifi: Bool, bluetooth: Bool = false, mediaFrames: Int32 = 480) {
        self.wifi = wifi
        self.mediaFrames = mediaFrames
        gapWait = bluetooth ? 0.045 : wifi ? 0.035 : 0
        ring_set_target(media.ring, bluetooth ? 60 : wifi ? 35 : 20)
        for track in Array(streams.keys) { finish(track, whole: false) }
        early.removeAll()
        canceled.removeAll()
        for lane in [media, wife, stereo, bed] { lane.node.volume = 0 }
    }

    func relayedVoice(_ id: UInt64) -> Bool {
        heard.contains(id) || [streams[.wife], streams[.wifeStereo]].compactMap { $0 }.contains {
            $0.id == id && ($0.hasAudio || !$0.queued.isEmpty)
        }
    }

    private func lane(_ track: RelayRecord.Track) -> Lane? {
        switch track {
        case .media: return media
        case .wife: return wife
        case .wifeStereo: return stereo
        case .bed: return bed
        default: return nil
        }
    }

    func control(_ record: RelayRecord, _ body: [String: Any]) {
        if let follow = body["follow"] as? String {
            pose.setFollowMode(follow)
        }
        switch body["action"] as? String {
        case "start":
            guard let raw = body["track"] as? UInt8, let track = RelayRecord.Track(rawValue: raw),
                  track != .media, !canceled.contains(record.stream), let lane = lane(track) else { return }
            finish(track, whole: false)
            streams[track] = Stream(lane, id: record.stream, wifi: wifi)
            let pending = early.filter { $0.track == track && $0.stream == record.stream }
            early.removeAll { $0.track == track }
            pending.sorted { $0.sample < $1.sample }.forEach(receive)
        case "end":
            if let stream = streams.values.first(where: { $0.id == record.stream }) {
                stream.final = record.sample
            }
        case "cancel":
            if !canceled.contains(record.stream) {
                if canceled.count == 32 { canceled.removeFirst() }
                canceled.append(record.stream)
            }
            early.removeAll { $0.stream == record.stream }
            if let track = streams.first(where: { $0.value.id == record.stream })?.key { finish(track, whole: false) }
        case "follow":
            if let mode = (body["follow"] as? String) ?? (body["mode"] as? String) {
                pose.setFollowMode(mode)
            }
        default: break
        }
    }

    func receive(_ record: RelayRecord) {
        guard !canceled.contains(record.stream) else { return }
        if record.track == .script {
            guard let stream = streams[.wife], stream.id == record.stream, stream.scripts.count < 8,
                  let script = try? JSONDecoder().decode(RoomScript.self, from: record.payload), script.rate > 0 else { return }
            stream.scripts.append((record.sample, script))
            return
        }
        let live = record.track == .media
        let frames = live ? mediaFrames : 480
        guard let lane = lane(record.track), record.sample % UInt64(frames) == 0 else { return }
        if record.track == .media, streams[.media] == nil {
            let stream = Stream(lane, id: record.stream, wifi: wifi, frames: frames)
            stream.expected = record.sample
            streams[.media] = stream
        }
        guard let stream = streams[record.track], stream.id == record.stream else {
            if early.count < 12 { early.append(record) }
            return
        }
        guard record.sample >= stream.expected else { return }
        let gap = record.sample - stream.expected
        if live {
            if gap > RelayMediaGap.window { stream.queued.removeAll(keepingCapacity: true) }
        } else if gap > 480 * 12 {
            finish(record.track, whole: false)
            return
        }
        stream.queued[record.sample] = record.payload
        pump(record.track, stream)
    }

    private func pump(_ track: RelayRecord.Track, _ stream: Stream) {
        let now = ProcessInfo.processInfo.systemUptime
        let live = track == .media
        let frames = UInt64(stream.frames)
        while true {
            if let data = stream.queued.removeValue(forKey: stream.expected) {
                if !stream.write(data, live: live) {
                    if live { _ = stream.write(nil, live: true) }
                    else { finish(track, whole: false); return }
                }
                stream.expected += frames
                stream.gapAt = nil
            } else if !stream.queued.isEmpty || (stream.final ?? 0) > stream.expected {
                if stream.gapAt == nil { stream.gapAt = now }
                let waited = now - stream.gapAt!
                if live, let next = stream.queued.keys.min() {
                    guard let conceal = RelayMediaGap.concealment(gap: next - stream.expected, frames: frames,
                                                                 waited: waited, reorderWait: gapWait) else { break }
                    if stream.decoder != nil {
                        for _ in 0..<conceal { _ = stream.write(nil, live: true) }
                    }
                    stream.expected = next
                } else {
                    if waited < gapWait { break }
                    if !stream.write(nil, live: false) { finish(track, whole: false); return }
                    stream.expected += frames
                }
            } else {
                break
            }
        }
        if let end = stream.final, stream.expected >= end {
            ring_finish(stream.lane.ring)
            if stream.played >= end {
                if stream.drainedAt == nil { stream.drainedAt = now }
                if now - stream.drainedAt! >= stream.lane.node.outputPresentationLatency {
                    finish(track, whole: true)
                }
            }
        }
    }

    private func finish(_ track: RelayRecord.Track, whole: Bool) {
        guard let stream = streams.removeValue(forKey: track) else { return }
        if track == .wife || track == .wifeStereo {
            if stream.played > 0 && stream.hasAudio {
                if heard.count == 32 { heard.removeFirst() }
                heard.append(stream.id)
            }
            report(stream.id, min(stream.final ?? stream.played, stream.played), whole, true)
        }
        if track == .wife {
            environment.reverbParameters.enable = false
            wife.node.reverbBlend = 0.0
            wife.node.position = AVAudio3DPoint(x: 0.4, y: 0, z: -0.4)
        }
        _ = ring_clear(stream.lane.ring)
    }

    func tick() {
        guard running else { return }
        pose.update(environment)
        for (track, stream) in streams { pump(track, stream) }
        var speaking = streams[.wifeStereo] != nil
        if let voice = streams[.wife] {
            speaking = voice.played > 0
            while voice.scripts.count > 1 && voice.played >= voice.scripts[1].at {
                voice.scripts.removeFirst()
            }
            if let sheet = voice.scripts.first, voice.played >= sheet.at {
                let sample = Int(Double(voice.played - sheet.at) * Double(sheet.script.rate) / sceneRate)
                let position = sheet.script.position(sample, head: pose.orientation)
                wife.node.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
                let lead = sheet.script.start
                speaking = sample >= lead && sample < lead + sheet.script.voiceFrames
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProgress >= 0.5 {
            lastProgress = now
            for track in [RelayRecord.Track.wife, .wifeStereo] {
                if let stream = streams[track] { report(stream.id, stream.played, false, false) }
            }
        }
        func gain(_ node: AVAudioSourceNode, _ target: Float, _ rate: Float) {
            node.volume += ((muted ? 0 : target) - node.volume) * rate
        }
        gain(media.node, mediaGain, 0.30)
        gain(wife.node, wifeGain, 0.30)
        gain(stereo.node, wifeGain, 0.30)
        gain(bed.node, streams[.bed] == nil ? 0 : bedGain * (speaking ? 0.22 : 1), speaking ? 0.12 : 0.035)
    }
}
