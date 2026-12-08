import CryptoKit
import Foundation
import Network
import WifeLink

/// USB 有线本地隧道监听器（127.0.0.1:24680，usbmux）：在优先级 USB > Wi-Fi/蓝牙PAN > BLE 中居最高位，同时承载零流量会话消息与 48 kHz 无损 PCM 音频。
final class RelayUSB {
    var record: (RelayRecord) -> Void = { _ in }
    var received: ([String: Any]) -> Void = { _ in }
    var connected: () -> Void = {}
    var disconnected: () -> Void = {}
    private(set) var session = false

    private let vault: Vault
    private var listener: NWListener?
    private var connection: NWConnection?
    private var pending = Data()
    private var outbound: SymmetricKey?
    private var inbound: SymmetricKey?
    private var sent: UInt64 = 0
    private var receivedCount: UInt64 = 0
    private var writes = 0
    private var messageID: UInt64 = 0
    private var parts = RelayMessageParts()
    private var route: UInt64 = 0

    init(vault: Vault) { self.vault = vault }

    func start() throws {
        guard listener == nil else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 24680)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.connection == nil else { return connection.cancel() }
            self.accept(connection)
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        close()
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready: self.read(connection)
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
            guard let self, self.connection === connection, self.receivedCount == 0 else { return }
            self.close()
        }
    }

    private func close() {
        guard let connection else { return }
        self.connection = nil
        session = false
        route = 0
        connection.cancel()
        pending.removeAll(keepingCapacity: true)
        parts = RelayMessageParts()
        outbound = nil
        inbound = nil
        sent = 0
        receivedCount = 0
        writes = 0
        messageID = 0
        disconnected()
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    private func sendBytes(_ bytes: Data, reliable: Bool = false) {
        guard let connection, writes < (reliable ? 256 : 16) else { return close() }
        writes += 1
        connection.send(content: RelayRecord.frame(bytes), completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, self.connection === connection else { return }
            self.writes -= 1
            if error != nil { self.close() }
        })
    }

    func send(_ record: RelayRecord, reliable: Bool = false) {
        guard let outbound else { return }
        sent += 1
        guard let nonce = try? Self.nonce(sent),
              let box = try? ChaChaPoly.seal(record.bytes, using: outbound, nonce: nonce,
                                             authenticating: RelayRecord.hello) else { return close() }
        sendBytes(box.ciphertext + box.tag, reliable: reliable)
    }

    @discardableResult
    func message(_ message: [String: Any]) -> Bool {
        guard session, outbound != nil else { return false }
        let data = JSON.data(message)
        guard !data.isEmpty, data.count <= RelayMessageParts.limit else { return false }
        messageID += 1
        let sid = messageID
        var offset = 0
        while offset < data.count {
            let part = RelayMessageParts.part(data, stream: sid, offset: offset)
            offset += part.payload.count
            send(part, reliable: true)
        }
        return true
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak connection] data, _, done, error in
            guard let self, let connection, self.connection === connection else { return }
            if let data { self.pending.append(data) }
            while self.connection === connection, self.pending.count >= 4 {
                let size = Int(RelayRecord.number(self.pending.prefix(4)))
                guard (1...RelayRecord.limit).contains(size) else { return self.close() }
                guard self.pending.count >= size + 4 else { break }
                let packet = Data(self.pending.dropFirst(4).prefix(size))
                self.pending.removeFirst(size + 4)
                if !self.consume(packet) { return self.close() }
            }
            if done || error != nil { self.close() }
            else if self.connection === connection { self.read(connection) }
        }
    }

    private func consume(_ packet: Data) -> Bool {
        if let inbound {
            receivedCount += 1
            guard packet.count >= 16, let nonce = try? Self.nonce(receivedCount),
                  let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: packet.dropLast(16), tag: packet.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: inbound, authenticating: RelayRecord.hello),
                  let parsed = RelayRecord(plain) else { return false }
            if parsed.track == .message {
                guard session else { return false }
                do {
                    if let data = try parts.receive(parsed) {
                        guard let message = JSON.object(data) else { return false }
                        received(message)
                    }
                } catch { return false }
                return true
            }
            if parsed.track == .control, let body = JSON.object(parsed.payload) {
                let action = body["action"] as? String
                if !session, action == "offer", body["messages"] as? Bool == true {
                    route = parsed.route
                    session = true
                    connected()
                } else if session, action == "pulse" {
                    send(RelayRecord(.control, route: route, payload: JSON.data(["action": "ping"])), reliable: true)
                    return true
                }
            }
            record(parsed)
            return true
        }
        let saved = vault.load()
        guard packet.count == 36, packet.starts(with: RelayRecord.hello),
              let link = (saved["key"] as? String).flatMap(Crypto.unb64),
              let device = (saved["dev"] as? String).flatMap(Crypto.unb64), device.count == 8 else { return false }
        let (key, phone) = Crypto.x25519()
        guard let keys = try? RelayRecord.usbKeys(key, peer: packet.suffix(32), link: link, hello: packet, phone: phone)
        else { return false }
        inbound = SymmetricKey(data: keys.prefix(32))
        outbound = SymmetricKey(data: keys.suffix(32))
        sendBytes(device + Crypto.seal(link, ["e": Crypto.b64(phone), "messages": true], aad: packet + device), reliable: true)
        return true
    }
}
