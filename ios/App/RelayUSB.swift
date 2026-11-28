import CryptoKit
import Foundation
import Network
import WifeLink

/// Only the USB tunnel reaches this listener. Its transport is independent of the chat connection.
final class RelayUSB {
    var record: (RelayRecord) -> Void = { _ in }
    var disconnected: () -> Void = {}
    private let vault: Vault
    private var listener: NWListener?
    private var connection: NWConnection?
    private var pending = Data()
    private var outbound: SymmetricKey?
    private var inbound: SymmetricKey?
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    private var writes = 0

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
            guard let self, self.connection === connection, self.received == 0 else { return }
            self.close()
        }
    }

    private func close() {
        guard let connection else { return }
        self.connection = nil
        connection.cancel()
        pending.removeAll(keepingCapacity: true)
        outbound = nil
        inbound = nil
        sent = 0
        received = 0
        writes = 0
        disconnected()
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    private func sendBytes(_ bytes: Data) {
        guard let connection, writes < 8 else { return close() }
        writes += 1
        connection.send(content: RelayRecord.frame(bytes), completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, self.connection === connection else { return }
            self.writes -= 1
            if error != nil { self.close() }
        })
    }

    func send(_ record: RelayRecord) {
        guard let outbound else { return }
        sent += 1
        guard let nonce = try? Self.nonce(sent),
              let box = try? ChaChaPoly.seal(record.bytes, using: outbound, nonce: nonce,
                                             authenticating: RelayRecord.hello) else { return close() }
        sendBytes(box.ciphertext + box.tag)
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
            received += 1
            guard packet.count >= 16, let nonce = try? Self.nonce(received),
                  let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: packet.dropLast(16), tag: packet.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: inbound, authenticating: RelayRecord.hello),
                  let parsed = RelayRecord(plain) else { return false }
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
        sendBytes(device + Crypto.seal(link, ["e": Crypto.b64(phone)], aad: packet + device))
        return true
    }
}
