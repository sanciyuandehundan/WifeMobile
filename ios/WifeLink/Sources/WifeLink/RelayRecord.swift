import CryptoKit
import Foundation

public struct RelayRecord {
    public enum Track: UInt8 {
        case control, media, wife, bed, script, wifeStereo, message
    }

    public static let limit = 16384
    public static let hello = Data("WMR1".utf8)
    public static let bleHello = Data("WMB1".utf8)
    public let track: Track
    public let route: UInt64
    public let stream: UInt64
    public let sample: UInt64
    public let payload: Data

    public init(_ track: Track, route: UInt64, stream: UInt64 = 0, sample: UInt64 = 0, payload: Data) {
        self.track = track
        self.route = route
        self.stream = stream
        self.sample = sample
        self.payload = payload
    }

    public init?(_ data: Data) {
        guard (25...Self.limit).contains(data.count), let track = Track(rawValue: data[data.startIndex]) else { return nil }
        let fields = data.dropFirst().prefix(24)
        self.init(track, route: Self.number(fields.prefix(8)), stream: Self.number(fields.dropFirst(8).prefix(8)),
                  sample: Self.number(fields.suffix(8)), payload: Data(data.dropFirst(25)))
    }

    public var bytes: Data {
        Data([track.rawValue]) + withUnsafeBytes(of: route.bigEndian) { Data($0) }
            + withUnsafeBytes(of: stream.bigEndian) { Data($0) }
            + withUnsafeBytes(of: sample.bigEndian) { Data($0) } + payload
    }

    public static func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }

    public static func frame(_ bytes: Data) -> Data {
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) } + bytes
    }

    public static func usbKeys(_ key: Curve25519.KeyAgreement.PrivateKey, peer: Data, link: Data,
                               hello: Data, phone: Data) throws -> Data {
        Crypto.hk(try Crypto.agree(key, peer) + link, Data("relay/usb/1".utf8) + hello + phone, 64)
    }

    public static func bleKeys(_ key: Curve25519.KeyAgreement.PrivateKey, peer: Data, link: Data,
                               hello: Data, phone: Data) throws -> Data {
        Crypto.hk(try Crypto.agree(key, peer) + link, Data("relay/ble/1".utf8) + hello + phone, 64)
    }
}

public struct RelayMessageParts {
    public static let limit = 4 * 1024 * 1024
    public static let piece = 512
    private var stream: UInt64 = 0
    private var index: UInt64 = 0
    private var data = Data()
    public enum Invalid: Error { case fragment }

    public init() {}

    public static func part(_ data: Data, stream: UInt64, offset: Int) -> RelayRecord {
        let payload = Data(data.dropFirst(offset).prefix(piece))
        let last: UInt64 = offset + payload.count == data.count ? 1 : 0
        return RelayRecord(.message, route: 0, stream: stream, sample: UInt64(offset / piece) * 2 + last, payload: payload)
    }

    public mutating func receive(_ record: RelayRecord) throws -> Data? {
        guard record.track == .message, record.route == 0, record.stream > 0,
              record.sample >> 1 == index, (index == 0 ? record.stream > stream : record.stream == stream),
              (1...Self.piece).contains(record.payload.count), data.count + record.payload.count <= Self.limit else {
            throw Invalid.fragment
        }
        stream = record.stream
        data.append(record.payload)
        if record.sample & 1 == 0 {
            index += 1
            return nil
        }
        let complete = data
        data = Data()
        index = 0
        return complete
    }
}

public enum RelayMediaGap {
    public static let window: UInt64 = 480 * 24

    public static func concealment(gap: UInt64, frames: UInt64, waited: Double, reorderWait: Double) -> UInt64? {
        guard gap > window || waited >= reorderWait else { return nil }
        // Keep the decoder continuous without replaying hundreds of milliseconds of missing audio.
        return min(gap, 960) / frames
    }
}

public struct ReplayWindow {
    public private(set) var highest: UInt64 = 0
    public private(set) var mask: UInt64 = 0

    public init() {}

    public func isFresh(_ seq: UInt64) -> Bool {
        guard seq > 0 else { return false }
        if seq > highest { return true }
        let delta = highest - seq
        return delta < 64 && (mask & (UInt64(1) << delta)) == 0
    }

    public mutating func accept(_ seq: UInt64) {
        if seq > highest {
            let shift = seq - highest
            mask = shift < 64 ? ((mask << shift) | 1) : 1
            highest = seq
        } else {
            mask |= UInt64(1) << (highest - seq)
        }
    }
}
