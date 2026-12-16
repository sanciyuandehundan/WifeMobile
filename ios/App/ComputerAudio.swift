import AVFoundation
import SwiftUI
import WifeLink

final class ComputerAudio: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var status = "暂未开启"
    @Published private(set) var tracking = false
    @Published private(set) var roomAnchored = false
    @Published private(set) var settling = false
    @Published var profile = HeadPose.Profile.desk { didSet { mixer.pose.profile = profile } }
    @Published var mediaVolume = 0.8 { didSet { mixer.mediaGain = Float(mediaVolume) } }
    @Published var wifeVolume = 0.8 { didSet { mixer.wifeGain = Float(wifeVolume) } }
    @Published var bedVolume = 0.6 { didSet { mixer.bedGain = Float(bedVolume) } }
    var muted = false { didSet { mixer.muted = muted } }
    var messageMix: AVAudioMixerNode? { mixer.messageMix }
    var hasLiveVoice: Bool { mixer.hasLiveVoice }
    func relayedVoice(_ stream: UInt64) -> Bool { mixer.relayedVoice(stream) }
    var stopMessage: () -> Void = {}
    var voiceEnded: () -> Void = {}

    private enum Via: Int, Hashable {
        case bluetooth = 0, wireless = 1, usb = 2
        var label: String {
            switch self {
            case .bluetooth: return "蓝牙"
            case .wireless: return "无线"
            case .usb: return "有线"
            }
        }
    }
    private struct Route: Equatable {
        let via: Via
        let token: UInt64
    }
    private let usb: RelayUSB
    private let ble: RelayBLE
    private let mixer = RelayMixer()
    private var effect: AVAudioUnit?
    private var creatingEffect = false
    private var session: Session?
    private var timer: DispatchSourceTimer?
    private var offered: [Via: Route] = [:]
    @Published private var active: Route?
    private var mediaStream: UInt64 = 0
    var activity: String? { active.map { $0.via.label + (settling ? " · 哄睡中" : " · 正在耳机里播放") } }
    private var lastPulse = 0.0
    private var lastReady = 0.0
    private var lastListen = 0.0
    private var nextPrepare = 0.0
    private var interrupted = false
    private var recording = false
    private var wantsBed = false
    private let incomingLock = NSLock()
    private var incoming: [(Data, Session)] = []
    private var draining = false

    init(usb: RelayUSB, ble: RelayBLE) {
        self.usb = usb
        self.ble = ble
        usb.record = { [weak self] in self?.receive($0, via: .usb) }
        ble.record = { [weak self] in self?.receive($0, via: .bluetooth) }
        mixer.report = { [weak self] stream, sample, whole, final in
            if final { DispatchQueue.main.async { [weak self] in self?.voiceEnded() } }
            guard let self, let active = self.active else { return }
            self.send(active, final ? "played" : "progress", stream: stream, sample: sample, info: ["whole": whole])
        }
        let notifications = NotificationCenter.default
        _ = notifications.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.routeChanged()
        }
        _ = notifications.addObserver(forName: .AVAudioEngineConfigurationChange, object: PhoneAudio.shared.engine, queue: .main) {
            [weak self] _ in DispatchQueue.main.async { self?.routeChanged() }
        }
        _ = notifications.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
            [weak self] note in
            guard let self, self.enabled else { return }
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            self.interrupted = type == AVAudioSession.InterruptionType.began.rawValue
            if self.interrupted { self.pause("系统打断，已暂停") }
            else { self.prepare() }
        }
    }

    func setEnabled(_ on: Bool) {
        guard enabled != on else { return }
        enabled = on
        if !on {
            session?.message(["type": "relay", "on": false])
            pause("暂未开启")
            offered.values.filter { $0.via == .wireless }.forEach { send($0, "bye") }
            offered = offered.filter { $0.key != .wireless }
            timer?.cancel()
            timer = nil
            wantsBed = false
            return
        }
        status = "等电脑连接"
        do { try usb.start() } catch { status = "数据线暂时连不上，试试无线连接" }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(15), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        lastListen = -100
        lastReady = -100
        nextPrepare = 0
        prepare()
    }

    func setSession(_ session: Session?) {
        if self.session === session { return }
        lost(.wireless)
        self.session = session
        lastListen = -100
    }

    func usbEnded() { lost(.usb) }
    func bluetoothEnded() { lost(.bluetooth) }

    func enqueue(_ bytes: Data, session: Session) {
        incomingLock.lock()
        if incoming.count < 48 { incoming.append((bytes, session)) }
        let schedule = !draining
        draining = true
        incomingLock.unlock()
        if schedule { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    private func drain() {
        incomingLock.lock()
        let packets = incoming
        incoming.removeAll(keepingCapacity: true)
        draining = false
        incomingLock.unlock()
        for (bytes, session) in packets where self.session === session {
            if let record = RelayRecord(bytes) { receive(record, via: .wireless) }
        }
    }

    func wireless(_ message: [String: Any]) {
        if message["type"] as? String == "relay-status" {
            if enabled && active == nil, let note = message["note"] as? String { status = note }
        } else if let bytes = (message["data"] as? String).flatMap(Crypto.unb64), let record = RelayRecord(bytes) {
            receive(record, via: .wireless)
        }
    }

    func prepareAnchorPanel() {
        if tracking { mixer.pose.requestCompassWindow(seconds: 5) }
        roomAnchored = mixer.pose.hasRoomAnchor
    }

    func calibrate() {
        if mixer.pose.calibrate() {
            roomAnchored = mixer.pose.hasRoomAnchor
            if let active { send(active, "calibrate", info: ["position": profile.rawValue]) }
        } else {
            status = "戴好耳机，轻轻转一下头再试"
        }
    }

    func alignToRoom() {
        if mixer.pose.alignToRoom() {
            status = "房间方向已对齐"
        } else if !mixer.pose.hasRoomAnchor {
            status = "先点一次「把现在的方向设为正前方」"
        } else {
            status = "把手机拿远一点，再试着对齐"
        }
    }

    func sleep() {
        guard let active else { return }
        wantsBed.toggle()
        send(active, "sleep", info: ["on": wantsBed])
    }

    func parkForRecording(voiceprint: Bool = false) -> (PhoneAudio.Mode, () -> Void) {
        // 录声纹时统一走带语音处理的 .record，确保声学特征与电话通话完全一致；日常躺床中转发消息仍保持 .bedRecord 不打断立体声路由
        let mode: PhoneAudio.Mode = (!voiceprint && PhoneAudio.shared.stereoHeadphones) ? .bedRecord : .record
        recording = true
        pause("按住说话，松手恢复耳机")
        return (mode, { [weak self] in
            guard let self else { return }
            self.recording = false
            self.nextPrepare = 0
            self.prepare()
        })
    }

    private func lost(_ via: Via) {
        offered.removeValue(forKey: via)
        if active?.via == via {
            clear()
            status = "正在重新连接"
        }
    }

    private func clear() {
        mixer.reset(wifi: false)
        active = nil
        mediaStream = 0
        settling = false
    }

    private func pause(_ note: String) {
        offered.values.forEach { send($0, "ready", info: ["on": false]) }
        if mixer.running { stopMessage() }
        clear()
        mixer.stop()
        tracking = false
        status = note
    }

    private func routeChanged() {
        guard enabled, !recording, !interrupted else { return }
        if mixer.running && (!PhoneAudio.shared.stereoHeadphones || !PhoneAudio.shared.engine.isRunning) {
            pause("换了耳机，已暂停")
        }
        prepare()
    }

    private func prepare() {
        guard enabled, !offered.isEmpty, !interrupted, !recording, !mixer.running else { return }
        guard let effect else {
            if !creatingEffect {
                creatingEffect = true
                RelayLimiter.make { [weak self] effect in
                    guard let self else { return }
                    self.creatingEffect = false
                    self.effect = effect
                    if effect == nil { self.status = "耳机声音没能打开" }
                    else { self.prepare() }
                }
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextPrepare else { return }
        nextPrepare = now + 2
        do {
            try mixer.start(effect)
            status = "耳机就绪，等电脑切换"
            lastReady = -100
        } catch {
            status = (error as? MicEncoder.Problem)?.errorDescription ?? "耳机声音没能打开，请重新连接"
        }
    }

    private func send(_ to: Route, _ action: String, stream: UInt64 = 0, sample: UInt64 = 0, info: [String: Any] = [:]) {
        let data = JSON.data(info.merging(["action": action]) { _, new in new })
        let record = RelayRecord(.control, route: to.token, stream: stream, sample: sample, payload: data)
        switch to.via {
        case .usb: usb.send(record, reliable: true)
        case .bluetooth: ble.send(record)
        case .wireless:
            if action == "played" || action == "sleep" {
                session?.confirmRelay(record.bytes)
            } else {
                session?.sendRelay(record.bytes)
            }
        }
    }

    private func receive(_ record: RelayRecord, via: Via) {
        let path = Route(via: via, token: record.route)
        if record.track == .control, let body = JSON.object(record.payload), body["action"] as? String == "offer" {
            offered[via] = path
            if enabled {
                prepare()
                send(path, "ready", info: ["on": mixer.running])
            }
            return
        }
        guard enabled else { return }
        if record.track != .control {
            if path == active && mixer.running && (record.track != .media || record.stream == mediaStream) {
                if record.track == .media { lastPulse = ProcessInfo.processInfo.systemUptime }
                mixer.receive(record)
            }
            return
        }
        guard let body = JSON.object(record.payload), let action = body["action"] as? String else { return }
        guard offered[via] == path else { return }
        switch action {
        case "active":
            let now = ProcessInfo.processInfo.systemUptime
            // 高优先级在线时严格选高优先级（USB > Wi-Fi/蓝牙PAN > BLE）；若高优先级已超 1.2s 无脉冲（如刚拔线），立即允许无缝降级接管
            let currentPriority = (active != nil && now - lastPulse <= 1.2) ? active!.via.rawValue : -1
            guard mixer.running, currentPriority <= via.rawValue else { return }
            if active == path && record.stream < mediaStream { return }
            if active != path || record.stream != mediaStream {
                clear()
                let mediaFrames: Int32 = via == .bluetooth && (body["media_ms"] as? Int) == 20 ? 960 : 480
                mixer.reset(wifi: via != .usb, bluetooth: via == .bluetooth, mediaFrames: mediaFrames)
                mediaStream = record.stream
                active = path
                status = via.label + " · 正在耳机里播放"
                if wantsBed { send(path, "sleep", info: ["on": true]) }
            }
            lastPulse = now
        case "inactive", "error":
            if active == path { clear() }
            if active == nil { status = (body["note"] as? String) ?? "等电脑连接" }
        case "sleep":
            if active == path {
                settling = body["on"] as? Bool ?? false
                wantsBed = settling
            }
        default:
            if active == path { mixer.control(record, body) }
        }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextPrepare && PhoneAudio.shared.stereoHeadphones { prepare() }
        if now - lastListen >= 2 {
            lastListen = now
            session?.message(["type": "relay", "on": true])
        }
        if now - lastReady >= 0.75 {
            lastReady = now
            offered.values.forEach { send($0, "ready", info: ["on": mixer.running]) }
        }
        if active != nil && now - lastPulse > 3 {
            clear()
            status = "电脑没有回应，等它重新连接"
        }
        mixer.tick()
        if tracking != mixer.pose.tracking { tracking = mixer.pose.tracking }
        if roomAnchored != mixer.pose.hasRoomAnchor { roomAnchored = mixer.pose.hasRoomAnchor }
    }
}
