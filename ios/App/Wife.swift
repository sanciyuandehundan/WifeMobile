import AVFoundation
import BackgroundTasks
import Network
import SwiftUI
import UIKit
import UserNotifications
import WifeLink

/// iPhone 应用全局状态：与电脑的链路（严格遵循优先级 USB > Wi-Fi/蓝牙PAN > BLE）、外网 蜂窝 切网即时自动重连、后台保活与离席唤醒。
final class Wife: ObservableObject {
    static let shared = Wife()
    static let fetchTask = "io.wife.mobile.fetch"

    @Published var appearance = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }

    @Published var paired = false
    @Published var computer = ""
    @Published var her = "她"
    @Published private(set) var avatar: UIImage?
    @Published private(set) var connectionVia: String?
    @Published private(set) var rttMs: Int?
    var connected: Bool { connectionVia != nil }
    var connectionStatus: String {
        if connected { return "已连上电脑" }
        return connecting ? "正在连接" : "未连接电脑"
    }
    @Published var connecting = false
    @Published var awake: Bool?
    @Published var away = false
    @Published var sleepAvailable = false
    @Published var sleeping = false
    @Published var pcBtPanProtected: Bool?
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
    @Published var typing = ""
    @Published private(set) var caption = ""
    @Published private(set) var speaking = false
    private var captionTurn: Int64?
    private var captionEnded = false
    private var captionExpiry: DispatchWorkItem?

    var presence: String {
        if !connected { return connecting ? "在找电脑上的她…" : "等她回来" }
        if awake == false { return "电脑上的她在休息" }
        if speaking || !typing.isEmpty { return "正在说话…" }
        if sleeping || computerAudio.settling { return "在哄你睡" }
        return awake == true ? "在陪着你" : "等她醒来"
    }

    @Published var inCall = false
    @Published var near = true
    @Published var speaker = true { didSet { voice?.speaker = speaker } }
    @Published var voiceReplies = UserDefaults.standard.bool(forKey: "voiceReplies") {
        didSet {
            UserDefaults.standard.set(voiceReplies, forKey: "voiceReplies")
            sendPreferences()
        }
    }
    @Published var autoPlayVoice = UserDefaults.standard.object(forKey: "autoPlayVoice") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoPlayVoice, forKey: "autoPlayVoice")
            if !autoPlayVoice { autoVoiceQueue.removeAll() }
        }
    }
    @Published var stayConnected = UserDefaults.standard.object(forKey: "stayConnected") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(stayConnected, forKey: "stayConnected")
            if !front { background() }
            updateNetworkWatch()
            updateSensors()
        }
    }
    @Published var mailConfig: MailConfig?
    @Published var addressNote = ""
    @Published var checkingMail = false
    @Published var cameraEnabled = UserDefaults.standard.bool(forKey: "cameraEnabled") {
        didSet {
            UserDefaults.standard.set(cameraEnabled, forKey: "cameraEnabled")
            updateSensors()
        }
    }
    @Published var hapticsEnabled = UserDefaults.standard.bool(forKey: "hapticsEnabled") {
        didSet {
            UserDefaults.standard.set(hapticsEnabled, forKey: "hapticsEnabled")
            if !hapticsEnabled { hapticEngine.stop() }
            updateSensors()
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
    @Published var deviceStateEnabled = UserDefaults.standard.bool(forKey: "deviceStateEnabled") {
        didSet {
            UserDefaults.standard.set(deviceStateEnabled, forKey: "deviceStateEnabled")
            sendPreferences()
            updateSensors()
        }
    }
    @Published var voiceprints = 0
    @Published var enrolling = ""
    @Published var enrollingBusy = false
    @Published var enrollFailed = false
    @Published var enrollConfirmed = 0
    @Published var note = ""

    let keep = Vault()
    let chat = Chat()
    let player = Player()
    private lazy var usb: RelayUSB = {
        let tunnel = RelayUSB(vault: keep)
        tunnel.received = { [weak self] in self?.heard($0) }
        tunnel.connected = { [weak self] in self?.usbConnected() }
        tunnel.disconnected = { [weak self] in
            guard let self else { return }
            self.computerAudio.usbEnded()
            self.updateConnection()
            if self.session == nil && (self.front || self.stayConnected || self.computerAudio.enabled) {
                self.reconnectImmediately(reopenSockets: true)
            }
        }
        return tunnel
    }()
    lazy var computerAudio: ComputerAudio = {
        let relay = ComputerAudio(usb: usb, ble: bluetooth)
        relay.stopMessage = { [weak self] in self?.player.stop() }
        relay.voiceEnded = { [weak self] in self?.playNextVoice() }
        return relay
    }()
    private lazy var bluetooth: RelayBLE = {
        let ble = RelayBLE(vault: keep)
        ble.received = { [weak self] in self?.heard($0) }
        ble.connected = { [weak self] in self?.bluetoothConnected() }
        ble.disconnected = { [weak self] in
            guard let self else { return }
            self.computerAudio.bluetoothEnded()
            self.updateConnection()
            // 拿着手机走出电脑蓝牙范围时，立即拉起 蜂窝 IPv6 或 DHT 外网无线会话
            if self.session == nil && (self.front || self.stayConnected || self.computerAudio.enabled) {
                self.reconnectImmediately(reopenSockets: true)
            }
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
    @Published private var hostGates: [String: Bool] = [:]
    lazy var link: WifeLink.Link = {
        let link = WifeLink.Link(keep: keep)
        link.onHere = { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
        link.onSocketLost = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.paired, self.front || self.stayConnected || self.computerAudio.enabled || self.inCall else { return }
                self.reconnectImmediately(reopenSockets: true)
            }
        }
        return link
    }()
    private var session: Session?
    private var voice: Voice?
    private var bedtime: Voice?
    private var ticker: DispatchSourceTimer?
    private let work = DispatchQueue(label: "wife", qos: .userInitiated)
    private let netQueue = DispatchQueue(label: "wife.netpath", qos: .utility)
    private var mailAttempted = false
    private var netMonitor: NWPathMonitor?
    private var netSignature = ""
    private var bgReconnectTask: UIBackgroundTaskIdentifier = .invalid
    private var front = false
    private var attempts = 0
    private var retry: DispatchWorkItem?
    private var resendWork: DispatchWorkItem?
    private var fetching: BGAppRefreshTask?
    private var fetchQuiet: DispatchWorkItem?
    private var autoVoiceQueue: [(id: String, relay: UInt64?)] = []
    private var sentItems = Set<String>()
    private var character = ""
    private var avatarID = ""
    private var clearingVoiceprint = false
    private var enrollmentStart = 0
    private var avatarFile: URL {
        let key = ChatCharacter.key(character: avatarID, name: "") ?? "none"
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wife-avatar-\(key).jpg")
    }

    init() {
        refresh()
        player.finished = { [weak self] in self?.playNextVoice() }
        phoneAudio.beforeRecording = { [weak self] voiceprint in
            guard let self else { return (.record, {}) }
            self.player.stop()
            if self.computerAudio.enabled { return self.computerAudio.parkForRecording(voiceprint: voiceprint) }
            self.bedtime?.pausePlayback()
            return (.record, { [weak self] in self?.bedtime?.resumePlayback() })
        }
        initSensors()
        _ = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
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
        mailConfig = (saved["mail"] as? [String: Any]).flatMap { MailConfig(fields: $0) }
        computer = (saved["here"] as? [String: Any])?["name"] as? String ?? ""
        showRole(name: saved["her"] as? String ?? "", character: saved["character"] as? String ?? "")
        selectAvatar(saved["avatar_id"] as? String ?? "")
    }

    private func showRole(name: String, character: String) {
        self.character = character
        let title = name.isEmpty ? "她" : name
        if her != title { her = title }
        let key = ChatCharacter.key(character: character, name: name) ?? "unassigned"
        guard key != chat.key else { return }
        clearCaption()
        chat.switchCharacter(key: key)
        resetChatPlayback()
        typing = ""
        items = chat.items
    }

    private func resetChatPlayback() {
        resendWork?.cancel()
        resendWork = nil
        sentItems.removeAll()
        autoVoiceQueue.removeAll()
        player.stop()
    }

    private func rememberRole(_ message: [String: Any]) {
        let name = message["name"] as? String ?? ""
        let character = message["character"] as? String ?? ""
        guard !name.isEmpty || !character.isEmpty else { return }
        let saved = keep.load()
        let id = message["avatar_id"] as? String ?? ""
        if saved["her"] as? String != name || saved["character"] as? String != character || saved["avatar_id"] as? String != id {
            keep.update {
                $0["her"] = name
                $0["character"] = character
                $0["avatar_id"] = id
            }
        }
        showRole(name: name, character: character)
        selectAvatar(id)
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

    // ── 前台、后台保活与网络切换监控 ──

    func foreground() {
        front = true
        endBackgroundReconnectTask()
        phoneAudio.stay(false)
        refresh()
        updateDedicatedLinks()
        updateNetworkWatch()
        updateSensors()
        healthLifeMonitor.refreshNow()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        guard paired else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if let session, !session.closed, !link.socketsDead {
            pace(session, 5)
            send(hello("open"))
            return
        }
        send(hello("open"))
        reconnectImmediately(reopenSockets: true, queryLan: true)
    }

    func background() {
        front = false
        autoVoiceQueue.removeAll()
        scheduleFetch()
        updateDedicatedLinks()
        updateNetworkWatch()
        updateSensors()
        guard !inCall else { return }
        guard paired, stayConnected || computerAudio.enabled || bedtime != nil else {
            phoneAudio.stay(false)
            retry?.cancel()
            retry = nil
            session?.hangUp()
            return
        }
        phoneAudio.stay(stayConnected)
        if let session {
            pace(session, 45)
        } else if stayConnected {
            reconnectImmediately(reopenSockets: true)
        }
        send(hello("standby"))
    }

    private func updateDedicatedLinks() {
        if paired && (front || stayConnected || computerAudio.enabled) {
            _ = computerAudio
            try? usb.start()
            bluetooth.start()
        } else {
            usb.stop()
            bluetooth.stop()
        }
    }

    /// 独立监听 Wi-Fi ↔ 蜂窝切网（不受感官开关制约）：脱离家庭 Wi-Fi 时立即重建 UDP 套接字并发起 IPv6/DHT 外网重连。
    private func updateNetworkWatch() {
        let shouldWatch = paired && (front || stayConnected || computerAudio.enabled || sleeping || inCall)
        if shouldWatch {
            guard netMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let kind: String
                if path.status != .satisfied {
                    kind = "none"
                } else if path.usesInterfaceType(.wifi) {
                    kind = "wifi"
                } else if path.usesInterfaceType(.cellular) {
                    kind = "cellular"
                } else if path.usesInterfaceType(.wiredEthernet) {
                    kind = "wired"
                } else {
                    kind = "other"
                }
                let sig = "\(kind):\(path.status == .satisfied)"
                DispatchQueue.main.async { [weak self] in
                    self?.handleNetworkPath(signature: sig, satisfied: path.status == .satisfied)
                }
            }
            monitor.start(queue: netQueue)
            netMonitor = monitor
        } else {
            netMonitor?.cancel()
            netMonitor = nil
            netSignature = ""
        }
    }

    private func handleNetworkPath(signature: String, satisfied: Bool) {
        let previous = netSignature
        netSignature = signature
        guard !previous.isEmpty, previous != signature, satisfied else { return }
        // 网络接口已切换（如离开家 Wi-Fi 切到 蜂窝，或刚回到家 Wi-Fi）：旧套接字绑定已失效，立即重开并拨号，无需等 180 秒超时
        if let old = session {
            old.close()
        }
        reconnectImmediately(reopenSockets: true, queryLan: signature.hasPrefix("wifi:"))
    }

    private func beginBackgroundReconnectTask() {
        guard !front, bgReconnectTask == .invalid else { return }
        bgReconnectTask = UIApplication.shared.beginBackgroundTask(withName: "WifeReconnect") { [weak self] in
            self?.endBackgroundReconnectTask()
        }
    }

    private func endBackgroundReconnectTask() {
        guard bgReconnectTask != .invalid else { return }
        let task = bgReconnectTask
        bgReconnectTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func reconnectImmediately(reopenSockets: Bool, queryLan: Bool = false, allowMail: Bool = true) {
        guard paired else { return }
        retry?.cancel()
        retry = nil
        attempts = 0
        mailAttempted = !allowMail
        if !front && stayConnected {
            phoneAudio.stay(true)
            beginBackgroundReconnectTask()
        }
        work.async {
            if reopenSockets && self.link.session == nil {
                self.link.reopen()
            }
            if queryLan {
                self.link.whereIs()
            }
            DispatchQueue.main.async { self.connect() }
        }
    }

    private func pace(_ session: Session, _ seconds: Int) {
        session.pingEvery = TimeInterval(seconds)
        session.message(["type": "pace", "ping": seconds])
    }

    func scheduleFetch() {
        let request = BGAppRefreshTaskRequest(identifier: Wife.fetchTask)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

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

    // ── 会话与通道优先级（USB > Wi-Fi/蓝牙PAN > BLE） ──

    private func sendPreferences() {
        send(["type": "prefs", "voice_replies": voiceReplies, "device_state": deviceStateEnabled])
    }

    private var needsMail: Bool {
        mailConfig == nil && (keep.load()["mailCleared"] as? Bool) != true
    }

    private func hello(_ app: String) -> [String: Any] {
        ["type": "hello", "app": app, "need_mail": needsMail, "sleep": true, "avatar_id": avatar == nil ? "" : avatarID,
         "voice_replies": voiceReplies, "device_state": deviceStateEnabled]
    }

    @discardableResult
    private func send(_ message: [String: Any]) -> Bool {
        if usb.session && usb.message(message) {
            return true
        }
        if let session, !session.closed {
            session.message(message)
            return true
        }
        return bluetooth.message(message)
    }

    private func updateConnection() {
        var parts: [String] = []
        if usb.session { parts.append("有线") }
        if session?.closed == false { parts.append("无线") }
        if bluetooth.session { parts.append("蓝牙") }
        let via: String? = parts.isEmpty ? nil : parts.joined(separator: "与")
        if connectionVia != via { connectionVia = via }
        if connected && note == "确认电脑上的 Wife 开着，再连一次。" { note = "" }
        if !connected {
            awake = nil
            pcBtPanProtected = nil
            sleepAvailable = false
            if enrollingBusy { enrollmentError("连接断了，请重新试一次") }
            typing = ""
            sentItems.removeAll()
            sentItemsAt.removeAll()
            if !hostGates.isEmpty {
                hostGates.removeAll()
            }
            hapticEngine.stop()
            updateSensors()
        }
    }

    private func usbConnected() {
        updateConnection()
        sentItems.removeAll()
        _ = usb.message(hello(front ? "open" : "standby"))
    }

    private func bluetoothConnected() {
        updateConnection()
        if !usb.session && session == nil {
            sentItems.removeAll()
            bluetooth.message(hello(front ? "open" : "standby"))
        }
    }

    func connect() {
        guard paired, session == nil, !connecting else { return }
        retry?.cancel()
        retry = nil
        connecting = true
        let allowMail = !mailAttempted && !connected && mailConfig != nil
        if allowMail { mailAttempted = true }
        let staying = !front && fetching == nil
        let app = front ? "open" : staying ? "standby" : "fetch"
        let relay = computerAudio
        if staying && stayConnected { beginBackgroundReconnectTask() }
        work.async {
            if self.link.socketsDead { self.link.reopen() }
            let made = self.link.dial(ping: staying ? 45 : 5, allowMail: allowMail) { session in
                session.onMessage = { [weak self, weak session] message in DispatchQueue.main.async {
                    guard let self else { return }
                    if let type = message["type"] as? String, type.hasPrefix("relay-"),
                       self.session !== session { return }
                    self.heard(message)
                } }
                session.onAudio = { [weak self] seq, frame in (self?.voice ?? self?.bedtime)?.heard(seq, frame) }
                session.onRelay = { [weak session] bytes in
                    if let session { relay.enqueue(bytes, session: session) }
                }
                session.onRtt = { [weak self, weak session] ms in
                    DispatchQueue.main.async {
                        guard let self, self.session === session else { return }
                        self.rttMs = ms
                    }
                }
                session.onClosed = { [weak self] in DispatchQueue.main.async { self?.closed(session) } }
            }
            DispatchQueue.main.async {
                self.connecting = false
                self.endBackgroundReconnectTask()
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
        retry?.cancel()
        retry = nil
        ticker?.cancel()
        self.session = session
        self.rttMs = nil
        computerAudio.setSession(session)
        updateConnection()
        sentItems.removeAll()
        note = ""
        attempts = 0
        mailAttempted = false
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
        self.rttMs = nil
        computerAudio.setSession(nil)
        link.ended()
        updateConnection()
        resendWork?.cancel()
        resendWork = nil
        sentItems.removeAll()
        stopBedtime()
        if inCall { stopCall(tell: false) }
        send(hello(front ? "open" : "standby"))
        if fetching != nil { fetched() } else { retryLater() }
    }

    private func retryLater() {
        retry?.cancel()
        retry = nil
        guard front || stayConnected || computerAudio.enabled, paired else { return }
        attempts += 1
        let wait = [2.0, 5, 10, 30][min(attempts - 1, 3)]
        let again = DispatchWorkItem { [weak self] in self?.connect() }
        retry = again
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: again)
    }

    // ── 处理电脑下行消息 ──

    private func heard(_ message: [String: Any]) {
        if fetching != nil { quietThenFetched(after: 3) }
        switch message["type"] as? String {
        case "relay-record", "relay-status":
            computerAudio.wireless(message)
        case "state":
            let wasAway = away
            let wasAwake = awake
            awake = message["awake"] as? Bool
            away = message["away"] as? Bool ?? false
            sleepAvailable = message["sleep"] as? Bool ?? false
            voiceprints = (message["voiceprint"] as? NSNumber)?.intValue ?? voiceprints
            pcBtPanProtected = message["bt_pan_protected"] as? Bool
            let gates = message["gates"] as? [String: Bool] ?? [:]
            if awake != true && inCall { clearCaption() }
            if gates != hostGates || awake != wasAwake {
                hostGates = gates
                if !hostAllows("haptics") { hapticEngine.stop() }
                updateSensors()
            }
            if hostAllows("health_sleep") && healthSleepEnabled {
                healthLifeMonitor.flushPendingSleepIfAuthorized()
            }
            rememberRole(message)
            if awake == true {
                resend()
            } else {
                resendWork?.cancel()
                resendWork = nil
                sentItems.removeAll()
            }
            // 电脑检测到人离开座位（away: false -> true）：若当前仅靠蓝牙/USB 连着而未建无线会话，立即自动拉起无线会话防走出房间断联
            if away && !wasAway {
                if !front && stayConnected { phoneAudio.stay(true) }
                if session == nil && (front || stayConnected || computerAudio.enabled) {
                    reconnectImmediately(reopenSockets: false)
                }
            }
        case "avatar":
            guard let id = message["id"] as? String, !id.isEmpty, id == avatarID, avatar == nil,
                  let jpeg = (message["jpeg"] as? String).flatMap(Crypto.unb64),
                  let image = UIImage(data: jpeg) else { return }
            avatar = image
            try? jpeg.write(to: avatarFile, options: .atomic)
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
        case "health_ack":
            if let key = message["night_key"] as? String, !key.isEmpty {
                healthLifeMonitor.acknowledgeSleep(nightKey: key)
            }
        case "got":
            let store = chatStore(for: message)
            for id in message["ids"] as? [String] ?? [] {
                store.update(id) { $0.pending = false }
                sentItems.remove(id)
                sentItemsAt.removeValue(forKey: id)
            }
            if store === chat {
                items = chat.items
                if awake == true { resend() }
            }
        case "reply":
            let final = message["final"] as? Bool == true
            let text = message["text"] as? String ?? ""
            typing = final ? "" : text
            if inCall, let turn = (message["turn"] as? NSNumber)?.int64Value {
                beginCaption(turn)
                if !text.isEmpty { caption = text }
                if final && !speaking && !captionEnded {
                    expireCaption(after: message["voiced"] as? Bool == true ? 30 : 2)
                }
            }
        case "speech":
            guard inCall, let turn = (message["turn"] as? NSNumber)?.int64Value else { return }
            if message["on"] as? Bool == true {
                if let current = captionTurn, current > turn { return }
                captionEnded = false
                beginCaption(turn)
                speaking = true
            } else if captionTurn == turn && !captionEnded {
                captionEnded = true
                speaking = false
                expireCaption(after: 2)
            }
        case "cancel":
            if !inCall || captionTurn == (message["turn"] as? NSNumber)?.int64Value {
                typing = ""
                clearCaption()
            }
        case "call":
            if let reason = message["note"] as? String { note = reason }
        case "voiceprint":
            guard enrollingBusy else { return }
            if let error = message["error"] as? String, !error.isEmpty {
                if error.contains("太短") || error.contains("人声") {
                    enrollmentError(error)
                } else {
                    enrollmentError("电脑没能记下这次更改，请稍后再试")
                }
            } else if let count = message["count"] as? Int,
                      (clearingVoiceprint ? count == 0 : count > enrollmentStart) {
                voiceprints = count
                enrollingBusy = false
                enrolling = clearingVoiceprint ? "声纹已清空" : "电脑记下了"
                if !clearingVoiceprint { enrollConfirmed += 1 }
            } else {
                enrollmentError("电脑还没确认，麻烦再试一次")
            }
        case "mail_cfg":
            if let config = MailConfig(fields: message),
               (message["force"] as? Bool) == true || needsMail {
                saveMail(config)
            }
        case "here":
            work.async { self.link.remember(message) }
        case "haptic":
            guard hapticsEnabled && hostAllows("haptics") else { return }
            let pattern = message["pattern"] as? String ?? ""
            let intensity = (message["intensity"] as? NSNumber)?.floatValue ?? 0.6
            let sharpness = (message["sharpness"] as? NSNumber)?.floatValue ?? 0.35
            let bpm = (message["bpm"] as? NSNumber)?.doubleValue
            let durationMs = (message["duration_ms"] as? NSNumber)?.intValue
            hapticEngine.play(pattern: pattern, intensity: intensity, sharpness: sharpness, bpm: bpm, durationMs: durationMs)
        case "follow", "spatial":
            if let mode = (message["follow"] as? String) ?? ((message["body"] as? [String: Any])?["follow"] as? String) {
                HeadPose.shared.setFollowMode(mode)
            }
        default:
            break
        }
    }

    private func selectAvatar(_ id: String) {
        guard id != avatarID else { return }
        avatarID = id
        avatar = id.isEmpty ? nil : UIImage(contentsOfFile: avatarFile.path)
    }

    private func herSaid(_ message: [String: Any]) {
        guard let id = message["id"] as? String else { return }
        let text = message["text"] as? String ?? ""
        let voice = (message["opus"] as? String).flatMap(Crypto.unb64)
        let ms = (message["ms"] as? NSNumber)?.intValue ?? 0
        let store = chatStore(for: message)
        let new = !store.has(id)
        let newVoice = voice.map { new || store.voice(id) != $0 } ?? false
        var saved = true
        if new {
            let rawT = (message["t"] as? NSNumber)?.int64Value ?? Crypto.now()
            saved = store.add(Item(id: id, his: false, t: rawT,
                           kind: voice == nil ? .text : .voice, text: text, ms: ms, link: message["link"] as? String),
                      voice: voice)
        } else if let voice, newVoice {
            saved = store.update(id, voice: voice) {
                $0.kind = .voice
                $0.ms = ms
            }
        }
        guard saved else { return }
        let rev = (message["rev"] as? NSNumber)?.intValue ?? (voice == nil ? 1 : 2)
        send(["type": "got", "ids": [id], "revs": [id: rev]])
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
            if let voice = chat.voice(id) { player.play(id, voice, rate: 48000, channels: 2, mix: computerAudio.messageMix) }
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

    // ── 手机上行发送 ──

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

    func pet() {
        guard hapticsEnabled && hostAllows("haptics") else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        touchSensor.reportGesture("pet", intensity: 0.7, durationMs: 500)
    }

    private var sentItemsAt: [String: Date] = [:]

    func hostAllows(_ gate: String) -> Bool {
        connected && awake == true && (hostGates[gate] ?? false)
    }

    private func initSensors() {
        cameraSampler.onFrame = { [weak self] jpeg, trigger, facing, ts in
            guard let self, self.connected, self.cameraEnabled, self.hostAllows("camera") else { return }
            self.send(["type": "camera_frame", "ts": ts, "trigger": trigger, "facing": facing, "jpeg": Crypto.b64(jpeg)])
        }
        touchSensor.onTouch = { [weak self] gesture, intensity, durationMs in
            guard let self, self.hapticsEnabled, self.hostAllows("haptics") else { return }
            self.send(["type": "touch", "gesture": gesture, "intensity": intensity, "duration_ms": durationMs])
        }
        heartRateMonitor.onReading = { [weak self] reading in
            guard let self, self.connected, self.heartRateEnabled, self.hostAllows("heart_rate") else { return }
            self.send([
                "type": "biometrics",
                "source": reading.source,
                "bpm": reading.bpm,
                "baseline_bpm": reading.baselineBpm,
                "delta_bpm": reading.deltaBpm,
                "trend": reading.trend,
                "quality": reading.quality,
                "ts_ms": reading.tsMs,
            ])
        }
        healthLifeMonitor.onHealth = { [weak self] payload in
            guard let self, self.connected, self.healthSleepEnabled, self.hostAllows("health_sleep") else { return }
            self.send(payload)
        }
        healthLifeMonitor.onUnavailable = { [weak self] reason in
            guard let self, self.healthSleepEnabled else { return }
            self.healthSleepEnabled = false
            self.note = reason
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
        touchSensor.setActive(paired && activeUI && hapticsEnabled && hostAllows("haptics"))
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
        } else if connected {
            send(["type": "state", "avatar_id": avatar == nil ? "" : avatarID])
        } else {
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

    private func resend() {
        resendWork?.cancel()
        resendWork = nil
        guard connected, awake == true, chat.key != "unassigned" else { return }
        let now = Date()
        var hasUnacked = false
        for item in chat.items where item.his && item.pending {
            if sentItems.contains(item.id) {
                if let last = sentItemsAt[item.id], now.timeIntervalSince(last) < 15.0 {
                    hasUnacked = true
                    continue
                }
            }
            guard send(wire(item)) else { return }
            sentItems.insert(item.id)
            sentItemsAt[item.id] = now
            hasUnacked = true
        }
        if hasUnacked {
            let again = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resendWork = nil
                guard self.connected, self.awake == true else { return }
                self.resend()
            }
            resendWork = again
            DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: again)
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
            player.play(item.id, recording, rate: item.his ? 16000 : 48000, channels: item.his ? 1 : 2, mix: computerAudio.messageMix)
        }
    }

    func toggleSleep() {
        if computerAudio.enabled { computerAudio.sleep(); return }
        guard connected, awake == true else {
            note = "先连上电脑上的她"
            return
        }
        guard sleepAvailable else {
            note = "她现在还没准备好哄睡"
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
        updateNetworkWatch()
        updateSensors()
    }

    private func stopBedtime() {
        sleeping = false
        guard let audio = bedtime else { updateNetworkWatch(); updateSensors(); return }
        bedtime = nil
        audio.stop()
        if !front && paired {
            if stayConnected { phoneAudio.stay(true) } else { session?.hangUp() }
        }
        updateNetworkWatch()
        updateSensors()
    }

    func recordingBedtime(_ on: Bool) {
        if on { bedtime?.pausePlayback() } else { bedtime?.resumePlayback() }
    }

    // ── 实时通话 ──

    func call() {
        guard let session else {
            note = connected ? "连上无线网络就能通话，现在可以发语音" : "还没连上电脑，连上了再打"
            connect()
            return
        }
        guard !computerAudio.enabled else {
            note = "先把电脑声音从耳机切回来，再打电话"
            return
        }
        guard !sleeping else {
            note = "先停下哄睡，再打电话"
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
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
                self.updateNetworkWatch()
                self.updateSensors()
                if self.cameraEnabled && self.hostAllows("camera") { self.cameraSampler.captureNow(trigger: "speech") }
                session.message(["type": "call", "on": true, "near": self.near])
            }
        }
    }

    private func beginCaption(_ turn: Int64) {
        if !captionEnded { captionExpiry?.cancel() }
        if captionTurn != turn {
            clearCaption()
            captionTurn = turn
        }
    }

    private func expireCaption(after seconds: TimeInterval) {
        captionExpiry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.clearCaption() }
        captionExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func clearCaption() {
        captionExpiry?.cancel()
        captionExpiry = nil
        captionTurn = nil
        captionEnded = false
        caption = ""
        speaking = false
    }

    func hangUp() { stopCall(tell: true) }

    private func stopCall(tell: Bool) {
        if tell { session?.message(["type": "call", "on": false]) }
        voice?.stop()
        voice = nil
        clearCaption()
        typing = ""
        inCall = false
        sleeping = false
        updateNetworkWatch()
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

    func setPanProtection(_ on: Bool) {
        send(["type": "bt-pan", "on": on])
    }

    func setComputerAudio(_ on: Bool) {
        guard !inCall else { return }
        if on {
            send(["type": "relay-retry"])
            player.stop()
            if sleeping {
                send(["type": "sleep", "on": false])
                stopBedtime()
            }
        }
        computerAudio.setEnabled(on)
        updateDedicatedLinks()
        updateNetworkWatch()
        updateSensors()
        if on && session == nil { connect() }
    }

    // ── 手机声纹录入上行 ──

    private func enrollmentError(_ reason: String) {
        enrollingBusy = false
        enrollFailed = true
        enrolling = reason
    }

    func enroll(_ recording: Data) {
        requestVoiceprint(["type": "enroll", "opus": Crypto.b64(recording)], clear: false)
    }

    func clearVoiceprint() {
        requestVoiceprint(["type": "enroll", "clear": true], clear: true)
    }

    private func requestVoiceprint(_ message: [String: Any], clear: Bool) {
        guard !enrollingBusy else { return }
        guard connected && awake == true else { return enrollmentError("等电脑上的她醒来再试试") }
        enrollmentStart = voiceprints
        clearingVoiceprint = clear
        enrollFailed = false
        enrollingBusy = true
        enrolling = "等电脑确认…"
        if !send(message) { enrollmentError("没能送到电脑，请再试一次") }
    }

    // ── 配对 ──

    func saveMail(_ config: MailConfig?) {
        keep.update { saved in
            saved["mail"] = config?.fields
            saved["mailCleared"] = config == nil
        }
        refresh()
        addressNote = mailConfig != config ? "钥匙串保存失败，请重试。" :
            (config == nil ? "已清除本机配置，不再自动接收。" : "邮箱配置已存入本机钥匙串。")
    }

    func checkMail() {
        guard !checkingMail else { return }
        checkingMail = true
        addressNote = "正在检查邮箱…"
        let link = self.link
        DispatchQueue.global(qos: .userInitiated).async {
            let success: Bool
            do {
                try link.checkMail()
                success = true
            } catch {
                success = false
            }
            DispatchQueue.main.async {
                self.checkingMail = false
                if success { self.addressUpdated() }
                else { self.addressNote = "未找到可用暗号，请检查邮箱配置和电脑同步状态。" }
            }
        }
    }

    func applyHereURI(_ uri: String) {
        guard paired else { note = "请先扫电脑上的配对码。"; return }
        guard link.applyHereURI(uri) else {
            addressNote = "暗号已过期、损坏或不属于这部手机。"
            return
        }
        addressUpdated()
    }

    private func addressUpdated() {
        addressNote = "地址已更新。"
        if let session, !inCall, bedtime == nil {
            session.hangUp()
            closed(session)
        }
        if session == nil { reconnectImmediately(reopenSockets: true, allowMail: false) }
    }

    func pair(_ qr: String) {
        setComputerAudio(false)
        usb.stop()
        bluetooth.stop()
        note = "正在和电脑配对…"
        let name = UIDevice.current.name
        work.async {
            let problem = self.link.pair(qr, phoneName: name)
            DispatchQueue.main.async {
                self.refresh()
                self.note = problem ?? ""
                if problem == nil {
                    self.selectAvatar("")
                    self.session?.hangUp()
                    self.connect()
                }
                self.updateDedicatedLinks()
                self.updateNetworkWatch()
                self.updateSensors()
            }
        }
    }
}
