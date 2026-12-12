import CoreBluetooth
import CryptoKit
import Foundation
import WifeLink

/// The paired Bluetooth peripheral is shared by chat and computer audio.
final class RelayBLE: NSObject, CBPeripheralManagerDelegate {
    static let serviceUUID = CBUUID(string: "7b5c9f10-3e4a-4b2c-9d61-57494645424c")
    static let ctrlRXUUID = CBUUID(string: "7b5c9f11-3e4a-4b2c-9d61-57494645424c")
    static let ctrlTXUUID = CBUUID(string: "7b5c9f12-3e4a-4b2c-9d61-57494645424c")
    static let audioRXUUID = CBUUID(string: "7b5c9f13-3e4a-4b2c-9d61-57494645424c")

    var record: (RelayRecord) -> Void = { _ in }
    var received: ([String: Any]) -> Void = { _ in }
    var connected: () -> Void = {}
    var disconnected: () -> Void = {}
    /// Optional timestamped connection state callback `(isConnected, unixTimestamp)`.
    var onConnectionChanged: ((Bool, TimeInterval) -> Void)?
    private(set) var session = false
    private(set) var lastConnectedAt: TimeInterval?
    private(set) var lastDisconnectedAt: TimeInterval?

    private let vault: Vault
    private var manager: CBPeripheralManager?
    private var serviceAdded = false
    private var ctrlRX: CBMutableCharacteristic?
    private var ctrlTX: CBMutableCharacteristic?
    private var audioRX: CBMutableCharacteristic?

    private var central: CBCentral?
    private var sessionToken: UInt64 = 0
    private var pending = Data()
    private var pendingSequence: UInt64?
    private var outboundBuffer = Data()
    private var control: [RelayRecord] = []
    private var messages: [Data] = []
    private var messageBytes = 0
    private var messageOffset = 0
    private var messageID: UInt64 = 0
    private var parts = RelayMessageParts()
    private var route: UInt64 = 0
    private var lastInbound = 0.0
    private var timer: DispatchSourceTimer?
    private var outbound: SymmetricKey?
    private var inbound: SymmetricKey?
    private var sent: UInt64 = 0
    private var window = ReplayWindow()
    private var audioBadCount = 0

    init(vault: Vault) {
        self.vault = vault
        super.init()
    }

    func start() {
        guard manager == nil else { return }
        serviceAdded = false
        manager = CBPeripheralManager(delegate: self, queue: .main)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: .seconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let manager, manager.state == .poweredOn {
            manager.stopAdvertising()
            manager.removeAllServices()
        }
        manager?.delegate = nil
        manager = nil
        serviceAdded = false
        ctrlRX = nil
        ctrlTX = nil
        audioRX = nil
        close()
    }

    private func ensureAdvertising() {
        guard let manager, manager.state == .poweredOn, serviceAdded, central == nil, !manager.isAdvertising else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
    }

    private func close() {
        let hadCentral = central != nil
        let hadSession = session
        central = nil
        session = false
        sessionToken &+= 1
        pending.removeAll(keepingCapacity: true)
        pendingSequence = nil
        outboundBuffer.removeAll(keepingCapacity: true)
        control.removeAll()
        messages.removeAll()
        messageBytes = 0
        messageOffset = 0
        messageID = 0
        parts = RelayMessageParts()
        outbound = nil
        inbound = nil
        sent = 0
        window = ReplayWindow()
        audioBadCount = 0
        if hadCentral || hadSession {
            let ts = Date().timeIntervalSince1970
            lastDisconnectedAt = ts
            disconnected()
            onConnectionChanged?(false, ts)
        }
        ensureAdvertising()
    }

    private static func uint64(_ bytes: Data) -> UInt64 {
        bytes.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func seqBytes(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func nonce(_ seqData: Data) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: Data(count: 4) + seqData)
    }

    private func tick() {
        guard session else {
            if central == nil { ensureAdvertising() }
            return
        }
        if ProcessInfo.processInfo.systemUptime - lastInbound > 8 { close(); return }
        send(RelayRecord(.control, route: route, payload: JSON.data(["action": "ping"])))
    }

    private func flushOutbound() {
        guard let manager, manager.state == .poweredOn, let central, let ctrlTX else { return }
        let maxLen = max(20, central.maximumUpdateValueLength)
        while true {
            if outboundBuffer.isEmpty {
                let next: RelayRecord
                if !control.isEmpty {
                    next = control.removeFirst()
                } else if let data = messages.first {
                    if messageOffset == 0 { messageID += 1 }
                    next = RelayMessageParts.part(data, stream: messageID, offset: messageOffset)
                    messageOffset += next.payload.count
                    if messageOffset == data.count {
                        messageOffset = 0
                        messageBytes -= data.count
                        messages.removeFirst()
                    }
                } else {
                    return
                }
                guard let packet = seal(next) else { close(); return }
                outboundBuffer = RelayRecord.frame(packet)
            }
            let chunkLen = min(maxLen, outboundBuffer.count)
            let chunk = Data(outboundBuffer.prefix(chunkLen))
            if manager.updateValue(chunk, for: ctrlTX, onSubscribedCentrals: [central]) {
                outboundBuffer.removeFirst(chunkLen)
            } else {
                break
            }
        }
    }

    private func seal(_ record: RelayRecord) -> Data? {
        guard let outbound else { return nil }
        sent += 1
        let seqData = Self.seqBytes(sent)
        guard let nonce = try? Self.nonce(seqData),
              let box = try? ChaChaPoly.seal(record.bytes, using: outbound, nonce: nonce,
                                             authenticating: RelayRecord.bleHello + seqData) else { return nil }
        return seqData + box.ciphertext + box.tag
    }

    func send(_ record: RelayRecord) {
        guard outbound != nil, control.count < 64 else { return }
        control.append(record)
        flushOutbound()
    }

    @discardableResult
    func message(_ message: [String: Any]) -> Bool {
        guard session else { return false }
        let data = JSON.data(message)
        guard data.count <= RelayMessageParts.limit, messageBytes + data.count <= 2 * RelayMessageParts.limit else { return false }
        messages.append(data)
        messageBytes += data.count
        flushOutbound()
        return true
    }

    private func openRecord(_ packet: Data) -> RelayRecord? {
        guard let inbound, packet.count >= 8 + 16 else { return nil }
        let seqData = Data(packet.prefix(8))
        let seq = Self.uint64(seqData)
        guard window.isFresh(seq) else { return nil }
        let body = packet.dropFirst(8)
        guard let nonce = try? Self.nonce(seqData),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body.dropLast(16), tag: body.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: inbound, authenticating: RelayRecord.bleHello + seqData),
              let parsed = RelayRecord(plain) else { return nil }
        window.accept(seq)
        return parsed
    }

    private func consumeControl(_ packet: Data, reserved: UInt64?) -> Bool {
        if inbound != nil {
            guard packet.count >= 8 + 16 else { return false }
            let seqData = Data(packet.prefix(8))
            let seq = Self.uint64(seqData)
            if seq != reserved && !window.isFresh(seq) { return true }
            let body = packet.dropFirst(8)
            guard let inbound, let nonce = try? Self.nonce(seqData),
                  let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body.dropLast(16), tag: body.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: inbound, authenticating: RelayRecord.bleHello + seqData),
                  let parsed = RelayRecord(plain) else { return false }
            window.accept(seq)
            audioBadCount = 0
            lastInbound = ProcessInfo.processInfo.systemUptime
            if parsed.track == .message {
                guard session else { return false }
                do {
                    if let data = try parts.receive(parsed) {
                        guard let message = JSON.object(data) else { return false }
                        received(message)
                    }
                } catch { return false }
            } else {
                record(parsed)
                if !session, parsed.track == .control, let body = JSON.object(parsed.payload),
                   body["action"] as? String == "offer", body["messages"] as? Bool == true {
                    route = parsed.route
                    session = true
                    let ts = Date().timeIntervalSince1970
                    lastConnectedAt = ts
                    connected()
                    onConnectionChanged?(true, ts)
                }
            }
            return true
        }
        let saved = vault.load()
        guard packet.count == 36, packet.starts(with: RelayRecord.bleHello),
              let link = (saved["key"] as? String).flatMap(Crypto.unb64),
              let device = (saved["dev"] as? String).flatMap(Crypto.unb64), device.count == 8 else { return false }
        let (key, phone) = Crypto.x25519()
        guard let keys = try? RelayRecord.bleKeys(key, peer: Data(packet.suffix(32)), link: link,
                                                  hello: packet, phone: phone) else { return false }
        inbound = SymmetricKey(data: keys.prefix(32))
        outbound = SymmetricKey(data: keys.suffix(32))
        let capabilities: [String: Any] = ["e": Crypto.b64(phone), "messages": true, "media_20ms": true]
        outboundBuffer = RelayRecord.frame(device + Crypto.seal(link, capabilities, aad: packet + device))
        flushOutbound()
        return true
    }

    private func consumeAudioDatagram(_ packet: Data) {
        guard inbound != nil else { return }
        if packet.count >= 8 + 16 {
            let seq = Self.uint64(Data(packet.prefix(8)))
            if seq == pendingSequence || !window.isFresh(seq) { return }
        }
        if let parsed = openRecord(packet) {
            audioBadCount = 0
            lastInbound = ProcessInfo.processInfo.systemUptime
            record(parsed)
        } else {
            audioBadCount += 1
            if audioBadCount >= 4 { close() }
        }
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        guard peripheral.state == .poweredOn else {
            serviceAdded = false
            close()
            return
        }
        guard !serviceAdded else {
            ensureAdvertising()
            return
        }
        let rx = CBMutableCharacteristic(type: Self.ctrlRXUUID, properties: [.write], value: nil, permissions: [.writeable])
        let tx = CBMutableCharacteristic(type: Self.ctrlTXUUID, properties: [.notify], value: nil, permissions: [.readable])
        let audio = CBMutableCharacteristic(type: Self.audioRXUUID, properties: [.writeWithoutResponse], value: nil,
                                            permissions: [.writeable])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [rx, tx, audio]
        ctrlRX = rx
        ctrlTX = tx
        audioRX = audio
        serviceAdded = true
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager, peripheral.state == .poweredOn, error == nil else {
            serviceAdded = false
            return
        }
        ensureAdvertising()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard peripheral === manager, characteristic.uuid == Self.ctrlTXUUID else { return }
        if self.central != nil { close() }
        self.central = central
        self.lastInbound = ProcessInfo.processInfo.systemUptime
        let token = sessionToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.sessionToken == token, self.inbound == nil else { return }
            self.close()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard peripheral === manager, characteristic.uuid == Self.ctrlTXUUID,
              self.central?.identifier == central.identifier else { return }
        close()
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        flushOutbound()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard peripheral === manager else { return }
        var firstControl: CBATTRequest?
        var controlOK = true
        for request in requests {
            let uuid = request.characteristic.uuid
            if uuid == Self.ctrlRXUUID {
                if firstControl == nil { firstControl = request }
                guard let current = central, request.central.identifier == current.identifier,
                      let value = request.value else {
                    controlOK = false
                    continue
                }
                pending.append(value)
                while central?.identifier == current.identifier, pending.count >= 4 {
                    let size = Int(RelayRecord.number(pending.prefix(4)))
                    guard (1...RelayRecord.limit).contains(size) else {
                        close()
                        controlOK = false
                        break
                    }
                    // Audio can advance the replay window while this reliable record spans several writes.
                    if inbound != nil, pendingSequence == nil, size >= 24, pending.count >= 12 {
                        let seq = Self.uint64(Data(pending.dropFirst(4).prefix(8)))
                        if window.isFresh(seq) { pendingSequence = seq }
                    }
                    guard pending.count >= size + 4 else { break }
                    let packet = Data(pending.dropFirst(4).prefix(size))
                    pending.removeFirst(size + 4)
                    let reserved = pendingSequence
                    pendingSequence = nil
                    if !consumeControl(packet, reserved: reserved) {
                        close()
                        controlOK = false
                        break
                    }
                }
            } else if uuid == Self.audioRXUUID {
                guard let current = central, request.central.identifier == current.identifier,
                      let value = request.value else { continue }
                consumeAudioDatagram(value)
            }
        }
        if let firstControl {
            peripheral.respond(to: firstControl, withResult: controlOK ? .success : .unlikelyError)
        }
    }
}
