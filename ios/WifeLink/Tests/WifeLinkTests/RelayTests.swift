import AudioRing
import Foundation
import XCTest
import WifeLink

final class RelayTests: XCTestCase {
    func testWireRecordUsesPCByteOrder() throws {
        let record = RelayRecord(.wife, route: 42, stream: 9, sample: 480, payload: Data([1, 2, 3]))
        let bytes: [UInt8] = [2, 0, 0, 0, 0, 0, 0, 0, 42, 0, 0, 0, 0, 0, 0, 0, 9,
                              0, 0, 0, 0, 0, 0, 1, 224, 1, 2, 3]
        XCTAssertEqual(record.bytes, Data(bytes))
        XCTAssertEqual(Array(RelayRecord.frame(record.bytes).prefix(4)), [0, 0, 0, 28])
        let parsed = try XCTUnwrap(RelayRecord(Data(bytes)))
        XCTAssertEqual(parsed.track, .wife)
        XCTAssertEqual(parsed.stream, 9)
        XCTAssertEqual(parsed.sample, 480)
        XCTAssertNil(RelayRecord(Data(bytes.prefix(24))))
    }

    func testRingShortSpeechDrainsAndResetDoesNotReplayQueuedFrames() throws {
        let ring = try XCTUnwrap(ring_create(48000, 1, 30))
        defer { ring_destroy(ring) }
        let old = [Float](repeating: 0.25, count: 480)
        var out = [Float](repeating: 0, count: 480)
        XCTAssertTrue(ring_write(ring, old, 480))
        XCTAssertEqual(ring_read(ring, &out, nil, 480, false), 0)
        let base = ring_clear(ring)
        XCTAssertEqual(base, 480)
        XCTAssertTrue(ring_write(ring, Array(repeating: -0.5, count: 480), 480))
        ring_finish(ring)
        XCTAssertEqual(ring_read(ring, &out, nil, 480, false), 480)
        XCTAssertEqual(ring_position(ring) - base, 480)
        XCTAssertEqual(Set(out), [-0.5])
    }

    func testBLEKeysAndReplayWindow() throws {
        let (aPriv, aPub) = Crypto.x25519()
        let (bPriv, bPub) = Crypto.x25519()
        let link = Data(0..<32)
        let hello = RelayRecord.bleHello + aPub
        let pcKeys = try RelayRecord.bleKeys(aPriv, peer: bPub, link: link, hello: hello, phone: bPub)
        let phoneKeys = try RelayRecord.bleKeys(bPriv, peer: aPub, link: link, hello: hello, phone: bPub)
        XCTAssertEqual(pcKeys.count, 64)
        XCTAssertEqual(pcKeys, phoneKeys)

        var window = ReplayWindow()
        XCTAssertFalse(window.isFresh(0))
        XCTAssertTrue(window.isFresh(1))
        window.accept(1)
        XCTAssertFalse(window.isFresh(1))
        XCTAssertTrue(window.isFresh(5))
        window.accept(5)
        XCTAssertTrue(window.isFresh(3))
        window.accept(3)
        XCTAssertFalse(window.isFresh(3))
        window.accept(70)
        XCTAssertFalse(window.isFresh(6))
        XCTAssertTrue(window.isFresh(7))
    }
}
