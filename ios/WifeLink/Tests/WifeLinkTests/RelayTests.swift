import AudioRing
import Foundation
import simd
import XCTest
import WifeLink

final class RelayTests: XCTestCase {
    func testLiveMediaWaitsForReorderingAndSkipsLongGaps() {
        XCTAssertNil(RelayMediaGap.concealment(gap: 960, frames: 960, waited: 0.03, reorderWait: 0.045))
        XCTAssertEqual(RelayMediaGap.concealment(gap: 960, frames: 960, waited: 0.05, reorderWait: 0.045), 1)
        XCTAssertEqual(RelayMediaGap.concealment(gap: 9600, frames: 480, waited: 0.05, reorderWait: 0.035), 2)
        XCTAssertEqual(RelayMediaGap.concealment(gap: 14400, frames: 960, waited: 0, reorderWait: 0.045), 1)
    }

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

    func testMessageFragmentsUsePCByteOrderAndJoinLargeJSON() throws {
        var parts = RelayMessageParts()
        let hello = Data(#"{"type":"hello"}"#.utf8)
        let single = RelayMessageParts.part(hello, stream: 1, offset: 0)
        let header: [UInt8] = [6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1]
        XCTAssertEqual(Array(single.bytes.prefix(25)), header)
        XCTAssertEqual(try parts.receive(single), hello)

        let json = Data(("{\"type\":\"card\",\"system\":\"" + String(repeating: "你好", count: 4000) + "\"}").utf8)
        for offset in stride(from: 0, to: json.count, by: RelayMessageParts.piece) {
            let part = RelayMessageParts.part(json, stream: 2, offset: offset)
            let bytes = Data([0xff]) + part.bytes
            let decoded = try XCTUnwrap(RelayRecord(bytes.dropFirst()))
            let joined = try parts.receive(decoded)
            if offset + part.payload.count == json.count {
                XCTAssertEqual(joined, json)
            } else {
                XCTAssertNil(joined)
            }
        }
        XCTAssertThrowsError(try parts.receive(single))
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

    func testWorldAnchorPreservesRoomAcrossHeadsetReconnect() {
        var anchor = WorldAnchor()
        anchor.anchorRoom(headYaw: 0.7, phoneWorldYaw: 0)
        XCTAssertEqual(anchor.roomWorldYaw ?? 99, 0, accuracy: 1e-5)

        let headInitial = simd_quatf(angle: 0.7, axis: SIMD3<Float>(0, 1, 0))
        let orientedInitial = anchor.orientation(head: headInitial)
        XCTAssertEqual(WorldAnchor.horizontalYaw(orientedInitial), 0, accuracy: 1e-4)

        anchor.resetHeadOffset()
        XCTAssertTrue(anchor.alignToRoom(headYaw: -1.2, phoneWorldYaw: -.pi / 2))
        let headReconnected = simd_quatf(angle: -1.2, axis: SIMD3<Float>(0, 1, 0))
        let orientedEast = anchor.orientation(head: headReconnected)
        XCTAssertEqual(WorldAnchor.horizontalYaw(orientedEast), -.pi / 2, accuracy: 1e-4)

        let tilted = simd_quatf(angle: -1.2, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: 0.3, axis: SIMD3<Float>(1, 0, 0))
        let forward = anchor.orientation(head: tilted).act(SIMD3<Float>(0, 0, -1))
        XCTAssertEqual(forward.y, sinf(0.3), accuracy: 1e-4)
    }
}
