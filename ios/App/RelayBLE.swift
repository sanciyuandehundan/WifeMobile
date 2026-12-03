import CoreBluetooth
import CryptoKit
import Foundation
import WifeLink

/// Direct Bluetooth Low Energy GATT peripheral for paired computer-audio relay (Opus frames + reliable control).
final class RelayBLE: NSObject, CBPeripheralManagerDelegate {
    static let serviceUUID = CBUUID(string: "7b5c9f10-3e4a-4b2c-9d61-57494645424c")
    static let ctrlRXUUID = CBUUID(string: "7b5c9f11-3e4a-4b2c-9d61-57494645424c")
    static let ctrlTXUUID = CBUUID(string: "7b5c9f12-3e4a-4b2c-9d61-57494645424c")
    static let audioRXUUID = CBUUID(string: "7b5c9f13-3e4a-4b2c-9d61-57494645424c")

    var record: (RelayRecord) -> Void = { _ in }
    var disconnected: () -> Void = {}

    private let vault: Vault
    private var manager: CBPeripheralManager?
    private var serviceAdded = false
    private var ctrlRX: CBMutableCharacteristic?
    private var ctrlTX: CBMutableCharacteristic?
    private var audioRX: CBMutableCharacteristic?

    private var central: CBCentral?
    private var sessionToken: UInt64 = 0
    private var pending = Data()
    private var outboundBuffer = Data()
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
    }

    func stop() {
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
        close(notifyDisconnected: false)
    }

    private func close(notifyDisconnected: Bool = true) {
        let hadCentral = central != nil
        central = nil
        sessionToken &+= 1
        pending.removeAll(keepingCapacity: true)
        outboundBuffer.removeAll(keepingCapacity: true)
        outbound = nil
        inbound = nil
        sent = 0
        window = ReplayWindow()
        audioBadCount = 0
        if hadCentral && notifyDisconnected {
            disconnected()
        }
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

    private func enqueueOutbound(_ payload: Data) {
        guard central != nil else { return }
        let framed = RelayRecord.frame(payload)
        guard outboundBuffer.count + framed.count <= 32768 else {
            close()
            return
        }
        outboundBuffer.append(framed)
        flushOutbound()
    }

    private func flushOutbound() {
        guard let manager, let central, let ctrlTX, !outboundBuffer.isEmpty else { return }
        let maxLen = max(20, central.maximumUpdateValueLength)
        while !outboundBuffer.isEmpty {
            let chunkLen = min(maxLen, outboundBuffer.count)
            let chunk = Data(outboundBuffer.prefix(chunkLen))
            if manager.updateValue(chunk, for: ctrlTX, onSubscribedCentrals: [central]) {
                outboundBuffer.removeFirst(chunkLen)
            } else {
                break
            }
        }
    }

    func send(_ record: RelayRecord) {
        guard let outbound else { return }
        sent += 1
        let seqData = Self.seqBytes(sent)
        guard let nonce = try? Self.nonce(seqData),
              let box = try? ChaChaPoly.seal(record.bytes, using: outbound, nonce: nonce,
                                             authenticating: RelayRecord.bleHello + seqData) else {
            close()
            return
        }
        enqueueOutbound(seqData + box.ciphertext + box.tag)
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

    private func consumeControl(_ packet: Data) -> Bool {
        if inbound != nil {
            guard packet.count >= 8 + 16 else { return false }
            let seqData = Data(packet.prefix(8))
            let seq = Self.uint64(seqData)
            if !window.isFresh(seq) { return true }
            let body = packet.dropFirst(8)
            guard let inbound, let nonce = try? Self.nonce(seqData),
                  let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body.dropLast(16), tag: body.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: inbound, authenticating: RelayRecord.bleHello + seqData),
                  let parsed = RelayRecord(plain) else { return false }
            window.accept(seq)
            audioBadCount = 0
            record(parsed)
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
        enqueueOutbound(device + Crypto.seal(link, ["e": Crypto.b64(phone)], aad: packet + device))
        return true
    }

    private func consumeAudioDatagram(_ packet: Data) {
        guard inbound != nil else { return }
        if packet.count >= 8 + 16 {
            let seq = Self.uint64(Data(packet.prefix(8)))
            if !window.isFresh(seq) { return }
        }
        if let parsed = openRecord(packet) {
            audioBadCount = 0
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
            close()
            return
        }
        guard !serviceAdded else { return }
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
        guard peripheral === manager, error == nil else {
            serviceAdded = false
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard peripheral === manager, characteristic.uuid == Self.ctrlTXUUID else { return }
        if self.central != nil { close() }
        self.central = central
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
                    guard pending.count >= size + 4 else { break }
                    let packet = Data(pending.dropFirst(4).prefix(size))
                    pending.removeFirst(size + 4)
                    if !consumeControl(packet) {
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
