import AVFoundation
import BackgroundTasks
import SwiftUI
import UIKit
import UserNotifications
import WifeLink

/// The app's one state: the link to the computer, the session on it, the conversation. Published values change on the
/// main thread only.
final class Wife: ObservableObject {
    static let shared = Wife()
    static let fetchTask = "io.wife.mobile.fetch"

    @Published var paired = false
    @Published var computer = ""
    @Published var her = "她"
    @Published private(set) var avatar: UIImage?
    @Published private(set) var connectionVia: String?
    var connected: Bool { connectionVia != nil }
    var connectionStatus: String {
        if let via = connectionVia { return "已连上（\(via)）" }
        return connecting ? "正在连接…" : "没连上"
    }
    @Published var connecting = false
    @Published var awake: Bool?
    @Published var away = false
    @Published var sleepAvailable = false
    @Published var sleeping = false
    @Published var muted = false {
        didSet {
            voice?.muted = muted
            bedtime?.muted = muted
            computerAudio.muted = muted
            if muted {
                autoVoiceQueue.removeAll()
                player.stop()
            }
        }
    }
    @Published var items: [Item] = []
    @Published var typing = ""                  // her reply as she writes it
    @Published var inCall = false
    @Published var near = true
    @Published var speaker = true { didSet { voice?.speaker = speaker } }
    @Published var voiceReplies = UserDefaults.standard.bool(forKey: "voiceReplies") {
        didSet {
            UserDefaults.standard.set(voiceReplies, forKey: "voiceReplies")
            send(["type": "prefs", "voice_replies": voiceReplies])
        }
    }
    @Published var autoPlayVoice = UserDefaults.standard.object(forKey: "autoPlayVoice") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoPlayVoice, forKey: "autoPlayVoice")
            if !autoPlayVoice { autoVoiceQueue.removeAll() }
        }
    }
    /// Connected in the background too, her words popping up at once (Stay: silence keeps iOS from stopping Wife).
    @Published var stayConnected = UserDefaults.standard.object(forKey: "stayConnected") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(stayConnected, forKey: "stayConnected")
            if !front { background() }
            updateSensors()
        }
    }
    @Published var cameraEnabled = UserDefaults.standard.bool(forKey: "cameraEnabled") {
        didSet {
            UserDefaults.standard.set(cameraEnabled, forKey: "cameraEnabled")
            updateSensors()
        }
    }
    @Published var hapticsEnabled = UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hapticsEnabled, forKey: "hapticsEnabled")
            if !hapticsEnabled { hapticEngine.stop() }
        }
    }
    @Published var heartRateEnabled = UserDefaults.standard.bool(forKey: "heartRateEnabled") {
        didSet {
            UserDefaults.standard.set(heartRateEnabled, forKey: "heartRateEnabled")
            updateSensors()
        }
    }
    @Published var healthSleepEnabled = UserDefaults.standard.bool(forKey: "healthSleepEnabled") {
        didSet {
            UserDefaults.standard.set(healthSleepEnabled, forKey: "healthSleepEnabled")
            updateSensors()
        }
    }
    @Published var motionActivityEnabled = UserDefaults.standard.bool(forKey: "motionActivityEnabled") {
        didSet {
            UserDefaults.standard.set(motionActivityEnabled, forKey: "motionActivityEnabled")
            updateSensors()
        }
    }
    @Published var deviceStateEnabled = UserDefaults.standard.object(forKey: "deviceStateEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(deviceStateEnabled, forKey: "deviceStateEnabled")
            updateSensors()
        }
    }
    @Published var voiceprints = 0
    @Published var enrolling = ""               // what the computer said about the last voiceprint recording
    @Published var note = ""

    let keep = Vault()
    let chat = Chat()
    let player = Player()
    lazy var computerAudio: ComputerAudio = {
        let relay = ComputerAudio(vault: keep, ble: bluetooth)
        relay.stopMessage = { [weak self] in self?.player.stop() }
        relay.voiceEnded = { [weak self] in self?.playNextVoice() }
        return relay
    }()
    private lazy var bluetooth: RelayBLE = {
        let ble = RelayBLE(vault: keep)
        ble.received = { [weak self] in self?.heard($0) }
        ble.connected = { [weak self] in self?.bluetoothConnected() }
        ble.disconnected = { [weak self] in
            self?.computerAudio.bluetoothEnded()
            self?.updateConnection()
        }
        return ble
    }()
    private let phoneAudio = PhoneAudio.shared
    private let cameraSampler = CameraSampler()
    private let hapticEngine = HapticEngine()
    private let touchSensor = TouchSensor()
    private let heartRateMonitor = HeartRateMonitor()
    private let healthLifeMonitor = HealthLifeMonitor()
    private let lifeStateMonitor = LifeStateMonitor(headPose: .shared)
    private var hostGates: [String: Bool] = [:]
    lazy var link: WifeLink.Link = {                 // SwiftUI has a Link of its own
        let link = WifeLink.Link(keep: keep)
        link.onHere = { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
        return link
    }()
    private var session: Session?
    private var voice: Voice?
    private var bedtime: Voice?
    private var ticker: DispatchSourceTimer?
    private let work = DispatchQueue(label: "wife", qos: .userInitiated)
    private var front = false
    private var attempts = 0
    private var retry: DispatchWorkItem?
    private var fetching: BGAppRefreshTask?
    private var fetchQuiet: DispatchWorkItem?
    private var autoVoiceQueue: [(id: String, relay: UInt64?)] = []
    private var sentItems = Set<String>()
    private var character = ""
    private var avatarID = ""
    private let avatarFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("wife-avatar.jpg")

    init() {
        refresh()
        player.finished = { [weak self] in self?.playNextVoice() }
        phoneAudio.beforeRecording = { [weak self] in
            guard let self else { return (.record, {}) }
            self.player.stop()
            if self.computerAudio.enabled { return self.computerAudio.parkForRecording() }
            self.bedtime?.pausePlayback()
            return (.record, { [weak self] in self?.bedtime?.resumePlayback() })
        }
        initSensors()
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                queue: .main) { [weak self] change in
            guard let self, self.bedtime != nil,
                  change.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                    AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            self.send(["type": "sleep", "on": false])
            self.stopBedtime()
            self.note = "耳机断开，哄睡停下了"
        }
    }

    func refresh() {
        let saved = keep.load()
        paired = saved["key"] != nil
        computer = (saved["here"] as? [String: Any])?["name"] as? String ?? ""
        let card = saved["card"] as? [String: Any] ?? [:]
        if let name = saved["her"] as? String {
            showRole(name: name, character: saved["character"] as? String ?? "")
        } else {
            showRole(name: card["name"] as? String ?? "", character: card["character"] as? String ?? "")
        }
        let id = saved["avatar_id"] as? String ?? ""
        if id != avatarID {
            avatar = id.isEmpty ? nil : UIImage(contentsOfFile: avatarFile.path)
            avatarID = avatar == nil ? "" : id
        }
    }

    private func showRole(name: String, character: String) {
        self.character = character
        let title = name.isEmpty ? "她" : name
        if her != title { her = title }
        let key = ChatCharacter.key(character: character, name: name) ?? "unassigned"
        guard key != chat.key else { return }
        chat.switchCharacter(key: key)
        resetChatPlayback()
        typing = ""
        items = chat.items
    }

    private func resetChatPlayback() {
        sentItems.removeAll()
        autoVoiceQueue.removeAll()
        player.stop()
    }

    private func rememberRole(_ message: [String: Any], card: Bool = false) {
        let name = message["name"] as? String ?? ""
        let character = message["character"] as? String ?? ""
        let saved = keep.load()
        // Old computers may send a cached card for a role they have already left.
        let authoritative = !card || message["character"] != nil
        let useRole = (!name.isEmpty || !character.isEmpty) && (authoritative || saved["her"] == nil)
        let cacheRole = useRole && authoritative && (saved["her"] as? String != name || saved["character"] as? String != character)
        if card || cacheRole {
            keep.update {
                if card { $0["card"] = message }
                if cacheRole {
                    $0["her"] = name
                    $0["character"] = character
                }
            }
        }
        if useRole { showRole(name: name, character: character) }
    }

    private func chatStore(for message: [String: Any]) -> Chat {
        guard message["her"] != nil || message["character"] != nil else { return chat }
        let key = ChatCharacter.key(character: message["character"] as? String ?? "", name: message["her"] as? String ?? "")
        return chat.store(for: key ?? "legacy")
    }

    func clearChat(key: String) {
        guard chat.key == key else { return }
        do {
            try chat.clear()
            resetChatPlayback()
            typing = ""
            items = chat.items
        } catch {
            note = "没能清空聊天记录"
        }
    }

    // ── in front, behind, woken by iOS ──

    func foreground() {
        front = true
        phoneAudio.stay(false)
        refresh()
        updateBluetooth()
        updateSensors()
        healthLifeMonitor.refreshNow()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        guard paired else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if let session {
            pace(session, 5)
            send(hello("open"))
            return
        }
        send(hello("open"))
        work.async {
            if self.link.session == nil { self.link.reopen() }     // iOS may have taken the sockets back
            self.link.whereIs()                                      // at home: learn the computer's addresses
            DispatchQueue.main.async { self.connect() }
        }
    }

    func background() {
        front = false
        autoVoiceQueue.removeAll()
        scheduleFetch()
        updateBluetooth()
        updateSensors()
        guard !inCall else { return }
        guard paired, stayConnected || computerAudio.enabled || bedtime != nil else {
            phoneAudio.stay(false)
            retry?.cancel()
            session?.hangUp()
            return
        }
        phoneAudio.stay(stayConnected)
        if let session { pace(session, 45) }
        send(hello("standby"))
    }

    private func updateBluetooth() {
        if paired && (front || stayConnected || computerAudio.enabled) {
            _ = computerAudio
            bluetooth.start()
        } else {
            bluetooth.stop()
        }
    }

    /// How often both sides ping: often in front, seldom in the background (protocol.md 会话).
    private func pace(_ session: Session, _ seconds: Int) {
        session.pingEvery = TimeInterval(seconds)
        session.message(["type": "pace", "ping": seconds])
    }

    func scheduleFetch() {
        let request = BGAppRefreshTaskRequest(identifier: Wife.fetchTask)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// iOS woke the app for a moment: fetch what she said meanwhile (the computer keeps it), show it, hang up.
    func fetch(_ task: BGAppRefreshTask) {
        scheduleFetch()
        DispatchQueue.main.async {
            guard self.paired, !self.front, !self.connected else {
                task.setTaskCompleted(success: true)
                return
            }
            self.fetching = task
            task.expirationHandler = { DispatchQueue.main.async { self.fetched() } }
            self.work.async {
                self.link.reopen()
                DispatchQueue.main.async { self.connect() }
            }
            self.quietThenFetched(after: 25)
        }
    }

    private func quietThenFetched(after seconds: Double) {
        fetchQuiet?.cancel()
        let done = DispatchWorkItem { [weak self] in self?.fetched() }
        fetchQuiet = done
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: done)
    }

    private func fetched() {
        guard let task = fetching else { return }
        fetching = nil
        fetchQuiet?.cancel()
        if !front { session?.hangUp() }
        task.setTaskCompleted(success: true)
    }

    // ── the session ──

    private func hello(_ app: String) -> [String: Any] {
        ["type": "hello", "app": app, "sleep": true, "avatar_id": avatarID, "voice_replies": voiceReplies]
    }

    @discardableResult
    private func send(_ message: [String: Any]) -> Bool {
        if let session, !session.closed {
            session.message(message)
            return true
        }
        return bluetooth.message(message)
    }

    private func updateConnection() {
        let wifi = session?.closed == false
        let via: String? = bluetooth.session ? (wifi ? "无线与蓝牙" : "蓝牙") : (wifi ? "无线" : nil)
        if connectionVia != via { connectionVia = via }
        if connected && note == "确认电脑上的 Wife 开着，再连一次。" { note = "" }
        if !connected {
            sleepAvailable = false
            typing = ""
            sentItems.removeAll()
        }
    }

    private func bluetoothConnected() {
        updateConnection()
        if session == nil {
            sentItems.removeAll()
            bluetooth.message(hello(front ? "open" : "standby"))
        }
    }

    func connect() {
        guard paired, session == nil, !connecting else { return }
        connecting = true
        let staying = !front && fetching == nil
        let app = front ? "open" : staying ? "standby" : "fetch"
        let relay = computerAudio
        work.async {
            let made = self.link.dial(ping: staying ? 45 : 5) { session in
                session.onMessage = { [weak session] message in DispatchQueue.main.async {
                    if let type = message["type"] as? String, type.hasPrefix("relay-"),
                       self.session !== session { return }
                    self.heard(message)
                } }
                session.onAudio = { [weak self] seq, frame in (self?.voice ?? self?.bedtime)?.heard(seq, frame) }
                session.onRelay = { [weak session] bytes in
                    if let session { relay.enqueue(bytes, session: session) }
                }
                session.onClosed = { DispatchQueue.main.async { self.closed(session) } }
            }
            DispatchQueue.main.async {
                self.connecting = false
                guard let made else {
                    if !self.connected { self.note = "确认电脑上的 Wife 开着，再连一次。" }
                    if self.fetching != nil { self.fetched() } else { self.retryLater() }
                    return
                }
                self.opened(made, app: app)
            }
        }
    }

    private func opened(_ session: Session, app: String) {
        self.session = session
        computerAudio.setSession(session)
        updateConnection()
        sentItems.removeAll()
        note = ""
        attempts = 0
        session.message(hello(app))
        let ticker = DispatchSource.makeTimerSource(queue: work)
        ticker.schedule(deadline: .now(), repeating: .milliseconds(100))
        ticker.setEventHandler { session.tick() }
        ticker.resume()
        self.ticker = ticker
    }

    private func closed(_ session: Session) {
        guard self.session === session else { return }
        ticker?.cancel()
        ticker = nil
        self.session = nil
        computerAudio.setSession(nil)
        link.ended()
        updateConnection()
        sentItems.removeAll()
        stopBedtime()
        if inCall { stopCall(tell: false) }
        send(hello(front ? "open" : "standby"))
        if fetching != nil { fetched() } else { retryLater() }
    }

    private func retryLater() {
        guard front || stayConnected || computerAudio.enabled, paired else { return }
        attempts += 1
        let wait = [2.0, 5, 10, 30][min(attempts - 1, 3)]
        let again = DispatchWorkItem { [weak self] in self?.connect() }
        retry = again
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: again)
    }

    // ── what the computer says ──

    private func heard(_ message: [String: Any]) {
        if fetching != nil { quietThenFetched(after: 3) }
        switch message["type"] as? String {
        case "relay-record", "relay-status":
            computerAudio.wireless(message)
        case "state":
            awake = message["awake"] as? Bool
            away = message["away"] as? Bool ?? false
            sleepAvailable = message["sleep"] as? Bool ?? false
            voiceprints = (message["voiceprint"] as? NSNumber)?.intValue ?? voiceprints
            if let rawGates = message["gates"] as? [String: Any] {
                var parsed: [String: Bool] = [:]
                for (key, value) in rawGates {
                    if let flag = value as? Bool { parsed[key] = flag }
                }
                if parsed != hostGates {
                    hostGates = parsed
                    if !hostAllows("haptics") { hapticEngine.stop() }
                    updateSensors()
                }
            }
            rememberRole(message)
            if let id = message["avatar_id"] as? String, id != avatarID, avatar != nil {
                clearAvatar()
            }
            if awake == true { resend() } else { sentItems.removeAll() }
        case "avatar":
            guard let id = message["id"] as? String, !id.isEmpty, id != avatarID,
                  let jpeg = (message["jpeg"] as? String).flatMap(Crypto.unb64),
                  let image = UIImage(data: jpeg) else { return }
            do {
                try jpeg.write(to: avatarFile, options: .atomic)
                keep.update { $0["avatar_id"] = id }
                avatarID = id
                avatar = image
            } catch {
                note = "头像没能保存"
            }
        case "sleep":
            if message["on"] as? Bool == true {
                startBedtime()
            } else {
                stopBedtime()
                if let reason = message["note"] as? String { note = reason }
            }
        case "her":
            herSaid(message)
        case "heard":
            guard let id = message["id"] as? String else { return }
            let store = chatStore(for: message)
            store.update(id) {
                $0.text = message["text"] as? String ?? ""
                $0.heard = message["ok"] as? Bool ?? true
            }
            if store === chat { items = chat.items }
        case "got":
            let store = chatStore(for: message)
            for id in message["ids"] as? [String] ?? [] {
                store.update(id) { $0.pending = false }
                sentItems.remove(id)
            }
            if store === chat {
                items = chat.items
                if awake == true { resend() }
            }
        case "reply":
            typing = message["final"] as? Bool == true ? "" : message["text"] as? String ?? ""
        case "cancel":
            typing = ""
        case "call":
            if let reason = message["note"] as? String { note = reason }
        case "voiceprint":
            voiceprints = (message["count"] as? NSNumber)?.intValue ?? voiceprints
            enrolling = message["error"] as? String ?? "电脑记下了"
        case "here":
            work.async { self.link.remember(message) }
        case "card":
            rememberRole(message, card: true)
            if awake == true { resend() }
        case "haptic":
            guard hapticsEnabled && hostAllows("haptics") else { return }
            let pattern = message["pattern"] as? String ?? ""
            let intensity = (message["intensity"] as? NSNumber)?.floatValue ?? 0.6
            let sharpness = (message["sharpness"] as? NSNumber)?.floatValue ?? 0.35
            let bpm = (message["bpm"] as? NSNumber)?.doubleValue
            let durationMs = (message["duration_ms"] as? NSNumber)?.intValue
            hapticEngine.play(pattern: pattern, intensity: intensity, sharpness: sharpness, bpm: bpm, durationMs: durationMs)
        default:
            break
        }
    }

    private func clearAvatar() {
        avatarID = ""
        avatar = nil
        keep.update { _ = $0.removeValue(forKey: "avatar_id") }
        try? FileManager.default.removeItem(at: avatarFile)
    }

    private func herSaid(_ message: [String: Any]) {
        guard let id = message["id"] as? String else { return }
        let text = message["text"] as? String ?? ""
        let voice = (message["opus"] as? String).flatMap(Crypto.unb64)
        let ms = (message["ms"] as? NSNumber)?.intValue ?? 0
        let store = chatStore(for: message)
        let new = !store.has(id)
        let newVoice = voice.map { new || store.voice(id) != $0 } ?? false
        if new {
            let rawT = (message["t"] as? NSNumber)?.int64Value ?? Crypto.now()
            store.add(Item(id: id, his: false, t: rawT,
                           kind: voice == nil ? .text : .voice, text: text, ms: ms, link: message["link"] as? String),
                      voice: voice)
        } else if let voice, newVoice {                              // her voice for words already here
            store.update(id, voice: voice) {
                $0.kind = .voice
                $0.ms = ms
            }
        }
        send(["type": "got", "ids": [id]])
        guard store === chat else { return }
        typing = ""
        items = chat.items
        if !front, new {
            notify(message["link"] == nil ? text : "给你看这个：\(text)")
        } else if newVoice, canAutoPlayVoice {
            let stream = (message["relay_stream"] as? NSNumber)?.uint64Value
            if let stream, computerAudio.relayedVoice(stream) { return }
            autoVoiceQueue.append((id, stream))
            playNextVoice()
        }
    }

    private var canAutoPlayVoice: Bool {
        front && autoPlayVoice && !inCall && !sleeping && !muted && !computerAudio.settling
    }

    private func playNextVoice() {
        guard !autoVoiceQueue.isEmpty else { return }
        guard canAutoPlayVoice else { autoVoiceQueue.removeAll(); return }
        while !autoVoiceQueue.isEmpty && player.playing == nil && !computerAudio.hasLiveVoice {
            let (id, stream) = autoVoiceQueue.removeFirst()
            if let stream, computerAudio.relayedVoice(stream) { continue }
            if let voice = chat.voice(id) { player.play(id, voice, rate: 48000, mix: computerAudio.messageMix) }
        }
    }

    private func notify(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = her
        content.body = text
        if !sleeping && !muted { content.sound = .default }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content,
                                                                     trigger: nil))
    }

    // ── what he sends ──

    func type(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if cameraEnabled && hostAllows("camera") { cameraSampler.captureNow(trigger: "speech") }
        post(Item(id: Crypto.b64(Crypto.bytes(8)), his: true, t: Crypto.now(), kind: .text, text: words, pending: true))
    }

    func sendVoice(_ recording: Data, ms: Int) {
        if cameraEnabled && hostAllows("camera") { cameraSampler.captureNow(trigger: "speech") }
        post(Item(id: Crypto.b64(Crypto.bytes(8)), his: true, t: Crypto.now(), kind: .voice, text: "", ms: ms, pending: true),
             voice: recording)
    }

    func sendTouch(_ gesture: String, intensity: Double = 0.7, durationMs: Int = 0) {
        touchSensor.reportGesture(gesture, intensity: intensity, durationMs: durationMs)
    }

    private func hostAllows(_ gate: String) -> Bool {
        hostGates[gate] ?? true
    }

    private func initSensors() {
        cameraSampler.onFrame = { [weak self] jpeg, trigger, facing, ts in
            guard let self, self.connected, self.cameraEnabled, self.hostAllows("camera") else { return }
            self.send(["type": "camera_frame", "ts": ts, "trigger": trigger, "facing": facing, "jpeg": Crypto.b64(jpeg)])
        }
        touchSensor.onTouch = { [weak self] gesture, intensity, durationMs in
            guard let self, self.connected else { return }
            self.send(["type": "touch", "gesture": gesture, "intensity": intensity, "duration_ms": durationMs])
        }
        heartRateMonitor.onReading = { [weak self] reading in
            guard let self, self.connected, self.heartRateEnabled, self.hostAllows("heart_rate") else { return }
            var payload: [String: Any] = [
                "type": "biometrics",
                "source": reading.source,
                "bpm": reading.bpm,
                "baseline_bpm": reading.baselineBpm,
                "delta_bpm": reading.deltaBpm,
                "trend": reading.trend,
                "quality": reading.quality,
                "ts_ms": reading.tsMs,
            ]
            if let hrv = reading.hrv { payload["hrv"] = hrv }
            self.send(payload)
        }
        healthLifeMonitor.onLatestHRV = { [weak self] hrv in
            self?.heartRateMonitor.updateRecentHRV(hrv)
        }
        healthLifeMonitor.onHealth = { [weak self] payload in
            guard let self, self.connected, self.healthSleepEnabled, self.hostAllows("health_sleep") else { return }
            self.send(payload)
        }
        lifeStateMonitor.onLifeState = { [weak self] payload in
            guard let self, self.connected else { return }
            var filtered = payload
            if !(self.motionActivityEnabled && self.hostAllows("motion_activity")) {
                filtered.removeValue(forKey: "motion")
                filtered.removeValue(forKey: "head")
            }
            if !(self.deviceStateEnabled && self.hostAllows("device_state")) {
                filtered.removeValue(forKey: "device")
                filtered.removeValue(forKey: "network")
            }
            guard filtered["motion"] != nil || filtered["head"] != nil || filtered["device"] != nil || filtered["network"] != nil else { return }
            self.send(filtered)
        }
    }

    private func updateSensors() {
        let activeUI = front || inCall
        let keepBg = activeUI || stayConnected || sleeping || computerAudio.enabled
        touchSensor.setActive(paired && activeUI)
        cameraSampler.setActive(paired && cameraEnabled && hostAllows("camera") && activeUI) { [weak self] in
            self?.cameraEnabled = false
            self?.note = "没有相机权限：在 iPhone 的设置里给 Wife 打开相机"
        }
        heartRateMonitor.setActive(paired && heartRateEnabled && hostAllows("heart_rate") && keepBg)
        healthLifeMonitor.setActive(paired && healthSleepEnabled && hostAllows("health_sleep") && keepBg)
        lifeStateMonitor.configure(
            motionEnabled: paired && motionActivityEnabled && hostAllows("motion_activity") && keepBg,
            deviceEnabled: paired && deviceStateEnabled && hostAllows("device_state") && keepBg
        )
    }

    /// A photo, its longest side made at most 1600 pixels (protocol.md).
    func sendPhoto(_ image: UIImage, caption: String = "") {
        let scale = min(1, 1600 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let smaller = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = smaller.jpegData(compressionQuality: 0.8) else { return }
        post(Item(id: Crypto.b64(Crypto.bytes(8)), his: true, t: Crypto.now(), kind: .photo, text: caption, pending: true),
             photo: jpeg)
    }

    private func post(_ item: Item, voice: Data? = nil, photo: Data? = nil) {
        guard chat.key != "unassigned" else {
            note = "先连上电脑，等她的名字显示出来再发消息"
            connect()
            return
        }
        chat.add(item, voice: voice, photo: photo)
        items = chat.items
        if connected, awake == true {
            resend()
        } else if !connected {
            connect()
        }
    }

    private func wire(_ item: Item) -> [String: Any] {
        var message: [String: Any] = ["id": item.id, "t": item.t, "her": her, "character": character]
        if voiceReplies { message["voice"] = true }
        switch item.kind {
        case .text:
            message["type"] = "say"
            message["text"] = item.text
        case .voice:
            message["type"] = "voice"
            message["ms"] = item.ms
            message["opus"] = Crypto.b64(chat.voice(item.id) ?? Data())
        case .photo:
            message["type"] = "photo"
            message["jpeg"] = Crypto.b64(chat.photo(item.id) ?? Data())
            if !item.text.isEmpty { message["text"] = item.text }
        }
        return message
    }

    /// His items the computer has not confirmed: sent again whenever she is awake on a new session.
    private func resend() {
        guard connected, chat.key != "unassigned" else { return }
        for item in chat.items where item.his && item.pending && !sentItems.contains(item.id) {
            guard send(wire(item)) else { return }
            sentItems.insert(item.id)
        }
    }

    func play(_ item: Item, from store: Chat? = nil) {
        autoVoiceQueue.removeAll()
        if player.playing == item.id {
            player.stop()
            return
        }
        guard !sleeping, !muted else { return }
        if let recording = (store ?? chat).voice(item.id) {
            player.play(item.id, recording, rate: item.his ? 16000 : 48000, mix: computerAudio.messageMix)
        }
    }

    func toggleSleep() {
        if computerAudio.enabled { computerAudio.sleep(); return }
        guard connected, awake == true else {
            note = "先连上电脑上的她"
            return
        }
        guard sleepAvailable else {
            note = "电脑上的 Wife 还没更新到哄睡版本"
            return
        }
        note = ""
        send(["type": "sleep", "on": !sleeping])
    }

    private func startBedtime() {
        guard let session, !sleeping, !computerAudio.enabled else { return }
        if !inCall {
            phoneAudio.stay(false)
            player.stop()
            let audio = Voice(session: session, playbackOnly: true)
            audio.muted = muted
            do {
                try audio.start()
                bedtime = audio
            } catch {
                audio.stop()
                session.message(["type": "sleep", "on": false])
                note = "声音没能打开，再试一次"
                return
            }
        }
        sleeping = true
        note = ""
        updateSensors()
    }

    private func stopBedtime() {
        sleeping = false
        guard let audio = bedtime else { updateSensors(); return }
        bedtime = nil
        audio.stop()
        if !front && paired {
            if stayConnected { phoneAudio.stay(true) } else { session?.hangUp() }
        }
        updateSensors()
    }

    func recordingBedtime(_ on: Bool) {
        if on { bedtime?.pausePlayback() } else { bedtime?.resumePlayback() }
    }

    // ── a call ──

    func call() {
        guard let session else {
            note = connected ? "实时通话需要无线连接，蓝牙可以发语音消息" : "还没连上电脑，连上了再打"
            connect()
            return
        }
        guard !computerAudio.enabled else {
            note = "先停电脑音频中转，再打电话"
            return
        }
        guard !sleeping else {
            note = "先停下哄睡，再打电话"
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    self.note = "没有麦克风权限就没法通话"
                    return
                }
                guard self.session === session, !self.inCall, !self.computerAudio.enabled else { return }
                self.player.stop()
                let voice = Voice(session: session)
                voice.muted = self.muted
                voice.speaker = self.speaker
                do {
                    try voice.start()
                } catch {
                    voice.stop()
                    self.note = "声音没能打开，再试一次"
                    return
                }
                self.voice = voice
                self.inCall = true
                self.updateSensors()
                if self.cameraEnabled && self.hostAllows("camera") { self.cameraSampler.captureNow(trigger: "speech") }
                session.message(["type": "call", "on": true, "near": self.near])
            }
        }
    }

    func hangUp() { stopCall(tell: true) }

    private func stopCall(tell: Bool) {
        if tell { session?.message(["type": "call", "on": false]) }
        voice?.stop()
        voice = nil
        inCall = false
        sleeping = false
        updateSensors()
        if !front, let session {
            if stayConnected {
                phoneAudio.stay(true)
                pace(session, 45)
            } else {
                session.hangUp()
            }
        }
    }

    func setNear(_ near: Bool) {
        self.near = near
        if inCall { session?.message(["type": "call", "on": true, "near": near]) }
    }

    func setComputerAudio(_ on: Bool) {
        guard !inCall else { return }
        if on {
            player.stop()
            if sleeping {
                send(["type": "sleep", "on": false])
                stopBedtime()
            }
        }
        computerAudio.setEnabled(on)
        updateBluetooth()
        updateSensors()
        if on && session == nil { connect() }
    }

    // ── his voiceprint, recorded on this phone ──

    func enroll(_ recording: Data) {
        guard connected else {
            enrolling = "还没连上电脑"
            return
        }
        enrolling = "电脑正在记…"
        if !send(["type": "enroll", "opus": Crypto.b64(recording)]) {
            enrolling = "蓝牙正在传消息，稍后再试"
        }
    }

    func clearVoiceprint() { send(["type": "enroll", "clear": true]) }

    // ── pairing ──

    func pair(_ qr: String) {
        setComputerAudio(false)
        bluetooth.stop()
        note = "正在和电脑配对…"
        work.async {
            let problem = self.link.pair(qr, phoneName: UIDevice.current.name)
            DispatchQueue.main.async {
                self.refresh()
                self.note = problem ?? ""
                if problem == nil {
                    self.clearAvatar()
                    self.session?.hangUp()
                    self.connect()
                }
                self.updateBluetooth()
                self.updateSensors()
            }
        }
    }

}
