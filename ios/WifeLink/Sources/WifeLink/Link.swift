import CryptoKit
import Foundation

/// 手机端持久化存储接口（Keychain）。
public protocol Keep: AnyObject {
    func load() -> [String: Any]
    func update(_ change: (inout [String: Any]) -> Void)
}

/// 手机端配对、寻址、直连拨号与只读 DHT 寻址（BEP 43 ro=1，零 STUN）。
public final class Link {
    public var onHere: ([String: Any]) -> Void = { _ in }
    public var onSocketLost: () -> Void = {}
    public private(set) var session: Session?
    private let keep: Keep
    private let socketLock = NSLock()
    private var sockets: Sockets!
    private var dht: Dht!
    private let seen = Crypto.Seen()
    private let lock = NSLock()
    private var waiting: [String: (DispatchSemaphore, Any?)] = [:]

    public init(keep: Keep) {
        self.keep = keep
        sockets = makeSockets()
        dht = Dht { [weak self] data, to in self?.currentSockets().send(data, to: to) }
        for (address, id) in keep.load()["nodes"] as? [String: String] ?? [:] {
            dht.add(address, id: Crypto.unb64(id))
        }
    }

    private func makeSockets() -> Sockets {
        let created = Sockets { [weak self] data, from in self?.received(data, from: from) }
        created.onDead = { [weak self] in self?.onSocketLost() }
        return created
    }

    private func currentSockets() -> Sockets {
        socketLock.lock()
        defer { socketLock.unlock() }
        return sockets
    }

    public var socketsDead: Bool { currentSockets().dead }

    public func here() -> [String: Any] { keep.load()["here"] as? [String: Any] ?? [:] }

    public func ended() { session = nil }

    /// 后台挂起唤醒或 Wi-Fi ↔ 4G/5G 切换后重建底层 UDP 套接字，避免旧接收线程失聪。
    public func reopen() {
        let fresh = makeSockets()
        socketLock.lock()
        let old = sockets
        sockets = fresh
        socketLock.unlock()
        old?.close()
    }

    private func received(_ data: Data, from: Endpoint) {
        guard let first = data.first else { return }
        if first == UInt8(ascii: "d") {
            dht.received(data, from: from)
        } else if data.starts(with: Data("WP1".utf8)), data.count > 35 {
            complete("pair:" + Crypto.b64(Data(data[data.startIndex + 3 ..< data.startIndex + 35])), data)
        } else if data.starts(with: Data("WM1".utf8)) {
            handshake(Data(data), from: from)
        } else if data.starts(with: Data("WC".utf8)), let session, data.count > 6,
                  Data(data[data.startIndex + 2 ..< data.startIndex + 6]) == session.sid {
            session.received(data, from: from)
        }
    }

    private func wait(_ key: String) {
        lock.lock()
        waiting[key] = (DispatchSemaphore(value: 0), nil)
        lock.unlock()
    }

    private func complete(_ key: String, _ value: Any) {
        lock.lock()
        if let entry = waiting[key], entry.1 == nil {
            waiting[key] = (entry.0, value)
            entry.0.signal()
        }
        lock.unlock()
    }

    private func answer(_ key: String, times: Int, everyMs: Int, attempt: () -> Void) -> Any? {
        lock.lock()
        let semaphore = waiting[key]?.0
        lock.unlock()
        for _ in 0..<times {
            attempt()
            if semaphore?.wait(timeout: .now() + .milliseconds(everyMs)) == .success { break }
        }
        lock.lock()
        defer { lock.unlock() }
        return waiting.removeValue(forKey: key)?.1
    }

    private func head(_ dev: Data) -> Data { Data("WM1".utf8) + dev }

    private func handshake(_ data: Data, from: Endpoint) {
        let saved = keep.load()
        guard let key = (saved["key"] as? String).flatMap(Crypto.unb64), let dev = (saved["dev"] as? String).flatMap(Crypto.unb64),
              data.count > 11 + 28, Data(data[3..<11]) == dev,
              let message = Crypto.open(key, Data(data[11...]), aad: head(dev)), seen.fresh(message) else { return }
        switch message["type"] as? String {
        case "here":
            remember(message)
        case "answer":
            complete("answer:" + (message["re"] as? String ?? ""), (message, from))
        default:
            break
        }
    }

    @discardableResult
    public func remember(_ here: [String: Any], beaconFor dev: Data? = nil) -> Bool {
        var here = here
        var accepted = false
        keep.update { saved in
            let old = saved["here"] as? [String: Any]
            if let dev {
                let previous = (saved["beaconTime"] as? NSNumber)?.int64Value ?? 0
                guard saved["dev"] as? String == Crypto.b64(dev),
                      let time = (here["t"] as? NSNumber)?.int64Value, time >= previous else { return }
                saved["beaconTime"] = time
            } else if let old, old["find"] as? String == "pair", here["find"] as? String == "pair",
                      here["type"] as? String != "paired" {
                here["away"] = old["away"] ?? []
            }
            accepted = true
            saved["here"] = here
            for address in here["nodes"] as? [String] ?? [] { dht.add(address) }
            saved["nodes"] = dht.nodes.mapValues { Crypto.b64($0) }
        }
        if accepted { onHere(here) }
        return accepted
    }

    public func applyHereURI(_ uri: String) -> Bool {
        let saved = keep.load()
        guard let key = (saved["key"] as? String).flatMap(Crypto.unb64),
              let dev = (saved["dev"] as? String).flatMap(Crypto.unb64),
              let here = MailBeacon.decodeHereURI(key: key, dev: dev, uri: uri) else { return false }
        return remember(here, beaconFor: dev)
    }

    public func checkMail() throws {
        let saved = keep.load()
        guard let key = (saved["key"] as? String).flatMap(Crypto.unb64),
              let dev = (saved["dev"] as? String).flatMap(Crypto.unb64),
              let fields = saved["mail"] as? [String: Any], let config = MailConfig(fields: fields)
        else { throw MailFailure.missing }
        let found = try MailBeacon.fetchLatestBeacon(config: config, dev: dev, key: key)
        guard let current = keep.load()["mail"] as? [String: Any], MailConfig(fields: current) == config,
              remember(found, beaconFor: dev) else { throw MailFailure.invalidResponse }
    }

    // ── 配对 ──

    public func pair(_ qr: String, phoneName: String) -> String? {
        if socketsDead { reopen() }
        guard let parts = URLComponents(string: qr), let items = parts.queryItems,
              let pc = items.first(where: { $0.name == "pc" })?.value.flatMap(Crypto.unb64),
              let secret = items.first(where: { $0.name == "s" })?.value.flatMap(Crypto.unb64) else {
            return "这不是 Wife 的配对码"
        }
        let lan = (items.first(where: { $0.name == "l" })?.value ?? "").split(separator: ",").compactMap { Endpoint(String($0)) }
        let (key, phone) = Crypto.x25519()
        let head = Data("WP1".utf8) + phone
        let request = head + Crypto.seal(Crypto.hk(secret, Data("pair".utf8)), Crypto.stamp(["name": phoneName]), aad: head)
        let waitingFor = "pair:" + Crypto.b64(phone)
        wait(waitingFor)
        guard let reply = answer(waitingFor, times: 8, everyMs: 700, attempt: {
            let sock = currentSockets()
            lan.forEach { sock.send(request, to: $0) }
        }) as? Data else {
            return "电脑没有回话：手机和电脑要连着同一个 WiFi，电脑上的配对码要还开着"
        }
        guard let link = try? Crypto.linkKey(key, phonePublic: phone, pcPublic: pc, secret: secret),
              let paired = Crypto.open(link, Data(reply[35...]), aad: head), let dev = paired["dev"] as? String else {
            return "配对码不对，或者已经作废了"
        }
        keep.update { $0 = ["key": Crypto.b64(link), "dev": dev] }
        remember(paired)
        return nil
    }

    // ── 寻址与拨号（Wi-Fi / 蓝牙 PAN / 外网 IPv6 / BT DHT） ──

    private func addresses(_ list: Any?) -> [Endpoint] { (list as? [String] ?? []).compactMap(Endpoint.init) }

    /// 局域网地址排序：Wi-Fi 内网优先于蓝牙 PAN（172.20.10.x），两者均优先于外网地址。
    private func orderedTargets(_ here: [String: Any]) -> [Endpoint] {
        let lan = addresses(here["lan"]).sorted { !$0.isBluetoothPan && $1.isBluetoothPan }
        return lan + addresses(here["away"])
    }

    public func whereIs() {
        if socketsDead { reopen() }
        let saved = keep.load()
        guard let key = (saved["key"] as? String).flatMap(Crypto.unb64), let dev = (saved["dev"] as? String).flatMap(Crypto.unb64)
        else { return }
        let packet = head(dev) + Crypto.seal(key, Crypto.stamp(["type": "where"]), aad: head(dev))
        let sock = currentSockets()
        addresses(here()["lan"]).forEach { sock.send(packet, to: $0) }
    }

    /// 并发拨叫已知局域网（Wi-Fi / 蓝牙 PAN）与外网 IPv6 地址；超时后按设置查一次加密草稿或只读 DHT，再直拨。
    public func dial(ping: Int = 5, allowMail: Bool = true, ready: (Session) -> Void) -> Session? {
        if socketsDead { reopen() }
        let saved = keep.load()
        guard let key = (saved["key"] as? String).flatMap(Crypto.unb64), let dev = (saved["dev"] as? String).flatMap(Crypto.unb64)
        else { return nil }
        let sid = Crypto.bytes(4)
        let (secret, ePhone) = Crypto.x25519()
        let offer = Crypto.stamp(["type": "offer", "sid": Crypto.b64(sid), "e": Crypto.b64(ePhone), "ping": ping])
        let packet = head(dev) + Crypto.seal(key, offer, aad: head(dev))
        let waitingFor = "answer:" + (offer["id"] as! String)
        wait(waitingFor)
        var reply = answer(waitingFor, times: 10, everyMs: 500) {
            let sock = currentSockets()
            orderedTargets(here()).forEach { sock.send(packet, to: $0) }
        }
        if reply == nil {
            switch here()["find"] as? String {
            case "mail" where allowMail:
                do { try checkMail() } catch { return nil }
            case "dht":
                guard let found = lookUp(key) else { return nil }
                remember(found)
            default:
                return nil
            }
            wait(waitingFor)
            reply = answer(waitingFor, times: 10, everyMs: 500) {
                let sock = currentSockets()
                orderedTargets(here()).forEach { sock.send(packet, to: $0) }
            }
        }
        guard let answered = reply as? ([String: Any], Endpoint),
              let ePc = (answered.0["e"] as? String).flatMap(Crypto.unb64),
              let keys = try? Crypto.sessionKeys(secret, peer: ePc, link: key, sid: sid, ePhone: ePhone, ePc: ePc)
        else { return nil }
        let session = Session(send: { [weak self] data, to in self?.currentSockets().send(data, to: to) }, sid: sid,
                              sendKey: keys.0, recvKey: keys.1, address: answered.1, pingEvery: TimeInterval(ping))
        ready(session)
        self.session = session
        return session
    }

    /// 在 DHT 上查找最新电脑地址（兼顾今日、昨日与跨 UTC 零点微小电脑快钟偏移 day + 1）。
    private func lookUp(_ key: Data) -> [String: Any]? {
        let today = Crypto.day()
        for day in [today, today - 1, today + 1] {
            guard let publicKey = try? Crypto.edPublic(Crypto.dhtSeed(key, day: day)),
                  let value = dht.get(publicKey, salt: Data("pc".utf8)),
                  let here = Crypto.open(key, value, aad: Data("pc".utf8)) else { continue }
            return here
        }
        return nil
    }
}
