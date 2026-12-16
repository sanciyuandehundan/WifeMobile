import CryptoKit
import simd
import XCTest
@testable import WifeLink

/// iPhone 与电脑协议测试向量核对（pc/tests/vectors.json），以及 Bencode 边界加固与路线 1/路线 2 房间锚点数学单测。
final class VectorsTests: XCTestCase {
    private let v: [String: [String: Any]] = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let data = try! Data(contentsOf: root.appendingPathComponent("pc/tests/vectors.json"))
        return try! JSONSerialization.jsonObject(with: data) as! [String: [String: Any]]
    }()

    private func hex(_ group: String, _ key: String) -> Data {
        let text = v[group]![key] as! String
        return Data(stride(from: 0, to: text.count, by: 2).map {
            UInt8(text[text.index(text.startIndex, offsetBy: $0)..<text.index(text.startIndex, offsetBy: $0 + 2)], radix: 16)! })
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    func testAddressBeacons() throws {
        let key = hex("link", "key")
        let dev = hex("beacon", "dev")
        let mail = try XCTUnwrap(v["beacon"]?["mail"] as? String)
        let uri = try XCTUnwrap(v["beacon"]?["uri"] as? String)
        let here = try XCTUnwrap(MailBeacon.decodeMailBeacon(key: key, dev: dev, text: mail))
        XCTAssertEqual(here["name"] as? String, "家")
        let address = try XCTUnwrap(MailBeacon.decodeHereURI(key: key, dev: dev, uri: uri))
        XCTAssertEqual(address["away"] as? [String], ["[2001:db8::1]:18766"])
        let wrongContext = "wife://here?v=1&d=\(Crypto.b64(dev))&p=" + String(mail.split(separator: ":").last!)
        XCTAssertNil(MailBeacon.decodeHereURI(key: key, dev: dev, uri: wrongContext))
        XCTAssertNil(MailBeacon.decodeHereURI(key: key, dev: Data(repeating: 7, count: 8), uri: uri))
        XCTAssertNil(MailBeacon.decodeMailBeacon(key: key, dev: dev, text: mail + "x"))
        var extra = here
        extra["nodes"] = ["private"]
        let encoded = MailBeacon.encodeMailBeacon(key: key, dev: dev, here: extra)
        let decoded = try XCTUnwrap(MailBeacon.decodeMailBeacon(key: key, dev: dev, text: encoded))
        XCTAssertNil(decoded["nodes"])
        let line = MailBeacon.encodeHereURI(key: key, dev: dev, here: decoded)
        XCTAssertEqual(MailBeacon.decodeHereURI(key: key, dev: dev, uri: line)?["find"] as? String, "mail")
    }

    func testReadOnlyIMAP() throws {
        let dev = hex("beacon", "dev")
        let key = hex("link", "key")
        let body = try XCTUnwrap(v["beacon"]?["mail"] as? String) + "\r\n"
        let config = try XCTUnwrap(MailConfig(fields: ["host": "imap.invalid", "user": "a", "password": "b\"c"]))
        XCTAssertNil(MailConfig(fields: ["host": "x", "user": "a\nb", "password": "c"]))
        XCTAssertEqual(MailReader.drafts([]), "INBOX")
        XCTAssertEqual(MailReader.drafts(["* LIST () \"/\" \"[Gmail]/Drafts\""]), "[Gmail]/Drafts")
        let transcript = ["* OK ready", "A1 OK login", "* LIST (\\Drafts \\HasNoChildren) \"/\" \"My Drafts\"",
                          "A2 OK list", "A3 OK examined", "* SEARCH 2 11 6", "A4 OK search",
                          "* 11 FETCH (BODY[TEXT] {\(body.utf8.count)}", body + ")", "A5 OK fetch",
                          "* BYE", "A6 OK logout", ""].joined(separator: "\r\n")
        var bytes = Data(transcript.utf8)
        var sent = [String]()
        let reader = MailReader(send: { sent.append(String(decoding: $0, as: UTF8.self)) }, receive: {
            let chunk = Data(bytes.prefix(7))
            bytes.removeFirst(chunk.count)
            return chunk
        })
        let here = try reader.fetch(config, dev: dev, key: key)
        XCTAssertEqual(here["name"] as? String, "家")
        XCTAssertEqual(sent, ["A1 LOGIN \"a\" \"b\\\"c\"\r\n", "A2 LIST \"\" \"*\"\r\n",
                              "A3 EXAMINE \"My Drafts\"\r\n",
                              "A4 SEARCH UNDELETED SUBJECT \"[WifeLink] \(Crypto.b64(dev))\"\r\n",
                              "A5 FETCH 11 BODY[TEXT]\r\n", "A6 LOGOUT\r\n"])
        let denied = MailReader(send: { _ in }, receive: { Data("* OK ready\r\nA1 NO denied\r\n".utf8) })
        XCTAssertThrowsError(try denied.fetch(config, dev: dev, key: key))
    }

    func testMailboxFallbackAndMissingBeacon() throws {
        let config = try XCTUnwrap(MailConfig(fields: ["host": "imap.invalid", "user": "a", "password": "test"]))
        XCTAssertEqual(MailConfig(fields: config.fields), config)
        XCTAssertNil(MailConfig(fields: ["host": "x", "port": 0, "user": "a", "password": "b"]))
        let replies = ["* OK ready", "A1 OK", "* LIST (\\Noselect \\Drafts) \"/\" Drafts", "A2 OK",
                       "A3 OK", "* SEARCH", "A4 OK", "A5 OK", ""].joined(separator: "\r\n")
        var sent = [String]()
        let reader = MailReader(send: { sent.append(String(decoding: $0, as: UTF8.self)) },
                                receive: { Data(replies.utf8) })
        XCTAssertThrowsError(try reader.fetch(config, dev: hex("beacon", "dev"), key: hex("link", "key")))
        XCTAssertTrue(sent.contains("A3 EXAMINE \"INBOX\"\r\n"))
        XCTAssertEqual(sent.last, "A5 LOGOUT\r\n")
    }

    private let there = Endpoint(host: "127.0.0.1", port: 1)

    func testHkdf() {
        XCTAssertEqual(hex(Crypto.hk(hex("hk", "ikm"), hex("hk", "info"))), v["hk"]!["out"] as? String)
    }

    func testSealedMessagesMatchAndOpen() {
        let json = Data((v["seal"]!["json"] as! String).utf8)
        let sealed = Crypto.seal(hex("seal", "key"), json: json, aad: hex("seal", "aad"), nonce: hex("seal", "nonce"))
        XCTAssertEqual(hex(sealed), v["seal"]!["out"] as? String)
        XCTAssertEqual(Crypto.open(hex("seal", "key"), sealed, aad: hex("seal", "aad"))?["type"] as? String, "where")
        XCTAssertNil(Crypto.open(hex("seal", "key"), sealed, aad: Data("WP1".utf8)))
    }

    func testLinkKeyFromThePairingCode() throws {
        let phone = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex("link", "phone_private"))
        XCTAssertEqual(hex(phone.publicKey.rawRepresentation), v["link"]!["phone_public"] as? String)
        let link = try Crypto.linkKey(phone, phonePublic: hex("link", "phone_public"), pcPublic: hex("link", "pc_public"),
                                      secret: hex("link", "secret"))
        XCTAssertEqual(hex(link), v["link"]!["key"] as? String)
    }

    func testTheDaysDhtKeyAndSignature() throws {
        let seed = Crypto.dhtSeed(hex("link", "key"), day: v["dht"]!["day"] as! Int)
        XCTAssertEqual(hex(try Crypto.edPublic(seed)), v["dht"]!["public"] as? String)
        let signed = Dht.signed(Data("pc".utf8), 5, Data("v".utf8))
        XCTAssertEqual(hex(signed), v["dht"]!["signed"] as? String)
        XCTAssertTrue(Crypto.edVerify(hex("dht", "public"), signed, hex("dht", "signature")))
        XCTAssertFalse(Crypto.edVerify(hex("dht", "public"), signed + Data([0]), hex("dht", "signature")))
    }

    func testSessionKeysAndTheFirstPacket() throws {
        let phone = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex("session", "phone_e_private"))
        let (toPc, toPhone) = try Crypto.sessionKeys(phone, peer: hex("session", "pc_e_public"), link: hex("link", "key"),
                                                     sid: hex("session", "sid"), ePhone: hex("session", "phone_e_public"),
                                                     ePc: hex("session", "pc_e_public"))
        XCTAssertEqual(hex(toPc), v["session"]!["to_pc"] as? String)
        XCTAssertEqual(hex(toPhone), v["session"]!["to_phone"] as? String)
        var sent: [Data] = []
        Session(send: { data, _ in sent.append(data) }, sid: hex("session", "sid"), sendKey: toPc, recvKey: toPhone, address: there)
            .message(json: Data(#"{"type":"say","text":"你好"}"#.utf8))
        XCTAssertEqual(hex(sent[0]), v["session"]!["first_message_packet"] as? String)
        var heard: [String] = []
        let computer = Session(send: { _, _ in }, sid: hex("session", "sid"), sendKey: toPhone, recvKey: toPc, address: there)
        computer.onMessage = { heard.append($0["text"] as! String) }
        computer.received(sent[0], from: there)
        computer.received(sent[0], from: there)            // 重放包被忽略
        XCTAssertEqual(heard, ["你好"])
    }

    func testLongMessagesArriveWhole() {
        var sent: [Data] = []
        let one = Crypto.bytes(32), two = Crypto.bytes(32), sid = Data([1, 2, 3, 4])
        let card = String(repeating: "她记得的事。", count: 800)
        Session(send: { data, _ in sent.append(data) }, sid: sid, sendKey: one, recvKey: two, address: there)
            .message(["card": card])
        var heard: [String] = []
        let phone = Session(send: { _, _ in }, sid: sid, sendKey: two, recvKey: one, address: there)
        phone.onMessage = { heard.append($0["card"] as! String) }
        sent.reversed().forEach { phone.received($0, from: there) }
        XCTAssertGreaterThan(sent.count, 10)
        XCTAssertEqual(heard, [card])
    }

    func testBencodeLikeTheComputerAndRejectsMalformedInput() {
        let encoded = Ben.keyed(["t": .text("aa"), "y": .text("q"), "q": .text("ping"), "a": .keyed(["id": .text("abc")])]).encoded()
        XCTAssertEqual(hex(encoded), v["bencode"]!["encoded"] as? String)
        XCTAssertEqual(Ben.decode(encoded)?["a"]?["id"]?.data, Data("abc".utf8))
        XCTAssertNil(Ben.decode(Data("li1e".utf8)))
        XCTAssertNil(Ben.decode(Data("d1:ai1e".utf8)))
        let deep = Data(repeating: UInt8(ascii: "l"), count: 64) + Data(repeating: UInt8(ascii: "e"), count: 64)
        XCTAssertNil(Ben.decode(deep))
    }

    func testWorldAnchorRoute1AndRoute2ARKit6DoFTransform() {
        var anchor = WorldAnchor()
        let head = simd_quatf(angle: 0.4, axis: SIMD3<Float>(0, 1, 0))
        anchor.anchorRoom(headYaw: WorldAnchor.horizontalYaw(head), phoneWorldYaw: 1.0)
        let route1 = anchor.pose(head: head)
        XCTAssertFalse(route1.is6DoF)
        XCTAssertEqual(route1.position, .zero)
        XCTAssertEqual(WorldAnchor.horizontalYaw(route1.orientation), 0, accuracy: 1e-4)

        var origin = matrix_identity_float4x4
        origin.columns.3 = SIMD4<Float>(1.0, 0.8, -2.0, 1.0)
        var camera = matrix_identity_float4x4
        camera.columns.3 = SIMD4<Float>(1.5, 1.2, -1.7, 1.0)
        let route2 = WorldAnchor.roomPoseFromARKit(cameraTransform: camera, anchorTransform: origin,
                                                   headphoneOrientation: route1.orientation)
        XCTAssertTrue(route2.is6DoF)
        XCTAssertEqual(route2.position.x, 0.5, accuracy: 1e-5)
        XCTAssertEqual(route2.position.y, 0.4, accuracy: 1e-5)
        XCTAssertEqual(route2.position.z, 0.3, accuracy: 1e-5)
    }

    func testAddressesReadLikeProtocolMd() {
        XCTAssertEqual(Endpoint("[2001:db8::1]:18766"), Endpoint(host: "2001:db8::1", port: 18766))
        XCTAssertEqual(Endpoint("192.168.5.2:18766")?.description, "192.168.5.2:18766")
        XCTAssertTrue(Endpoint("172.20.10.2:18766")?.isBluetoothPan == true)
        XCTAssertNil(Endpoint("no-port"))
    }
}
