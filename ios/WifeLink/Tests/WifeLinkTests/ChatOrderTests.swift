import Foundation
import XCTest
import WifeLink

final class ChatOrderTests: XCTestCase {
    private struct Line: ChatOrderItem, Equatable {
        let his: Bool
        var t: Int64
        var pending = false
        var heard: Bool?
        var link: String?
    }

    func testConfirmedInversionsSwap() {
        var lines = [Line(his: false, t: 1000), Line(his: true, t: 1005)]
        ChatOrderFix.repair(&lines)
        XCTAssertEqual(lines, [Line(his: true, t: 1005), Line(his: false, t: 1006)])

        lines += [Line(his: false, t: 1100), Line(his: true, t: 1105),
                  Line(his: false, t: 1200), Line(his: true, t: 1205)]
        ChatOrderFix.repair(&lines)
        XCTAssertEqual(lines.map(\.his), [true, false, true, false, true, false])
        XCTAssertEqual(lines.map(\.t), [1005, 1006, 1105, 1106, 1205, 1206])
    }

    func testPreservesNormalConversation() {
        for original in [
            [Line(his: true, t: 1000), Line(his: false, t: 1005), Line(his: true, t: 2000)],
            [Line(his: false, t: 1000), Line(his: true, t: 1005, pending: true)],
            [Line(his: false, t: 1000), Line(his: true, t: 1005, heard: false)],
            [Line(his: false, t: 1000, link: "视频"), Line(his: true, t: 1005)],
            [Line(his: false, t: 1000), Line(his: true, t: 91_001)],
            [Line(his: false, t: 1000), Line(his: true, t: 1005), Line(his: false, t: 1006)],
        ] {
            var lines = original
            ChatOrderFix.repair(&lines)
            XCTAssertEqual(lines, original)
        }
    }

    func testNormalizesBackwardAndEqualTimesWithoutSorting() {
        var lines = [Line(his: true, t: 4000), Line(his: false, t: 3900), Line(his: true, t: 4001)]
        ChatOrderFix.repair(&lines)
        XCTAssertEqual(lines.map(\.his), [true, false, true])
        XCTAssertEqual(lines.map(\.t), [4000, 4001, 4002])
    }

    func testCharacterKeysAreSafeAndStable() throws {
        let key = try XCTUnwrap(ChatCharacter.key(character: "../角色/α", name: "旧名字"))
        XCTAssertEqual(key, "d5cbd0ab2c84c636")
        XCTAssertNotNil(key.range(of: "^[a-f0-9]{16}$", options: .regularExpression))
        XCTAssertEqual(key, ChatCharacter.key(character: "../角色/α", name: "新名字"))
        XCTAssertNotEqual(key, ChatCharacter.key(character: "角色乙", name: "旧名字"))
        XCTAssertNotEqual(key, ChatCharacter.key(character: "", name: "../角色/α"))
        XCTAssertNotEqual(ChatCharacter.key(character: "", name: "角色甲"), ChatCharacter.key(character: "", name: "角色乙"))
        XCTAssertEqual(ChatCharacter.key(character: "", name: "角色甲"), ChatCharacter.key(character: "", name: "角色甲"))
        XCTAssertNil(ChatCharacter.key(character: "", name: ""))
    }
}
