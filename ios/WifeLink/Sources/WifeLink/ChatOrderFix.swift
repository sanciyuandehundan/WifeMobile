import CryptoKit
import Foundation

public enum ChatCharacter {
    public static func key(character: String, name: String) -> String? {
        guard !character.isEmpty || !name.isEmpty else { return nil }
        let identity = character.isEmpty ? "name:\(name)" : "id:\(character)"
        return SHA256.hash(data: Data(identity.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public protocol ChatOrderItem {
    var his: Bool { get }
    var t: Int64 { get set }
    var pending: Bool { get }
    var heard: Bool? { get }
    var link: String? { get }
}

public enum ChatOrderFix {
    public static let version = 1

    public static func repair<Item: ChatOrderItem>(_ items: inout [Item]) {
        func inverted(_ at: Int) -> Bool {
            guard at + 1 < items.count else { return false }
            let her = items[at], his = items[at + 1]
            return !her.his && her.link == nil && his.his && !his.pending && his.heard != false
                && (0...90_000).contains(his.t - her.t)
        }

        // A reply that can already follow a question should stay there. Legacy records have no reply IDs.
        var unanswered = 0
        var at = 0
        while at < items.count {
            if items[at].his {
                unanswered += 1
            } else if unanswered > 0, items[at].link == nil {
                unanswered -= 1
            } else if inverted(at) {
                let next = at + 2
                let forward = next < items.count && !items[next].his && items[next].t >= items[at + 1].t && !inverted(next)
                if !forward {
                    items.swapAt(at, at + 1)
                    at += 1
                }
            }
            at += 1
        }

        for at in items.indices.dropFirst() where items[at].t <= items[at - 1].t {
            items[at].t = items[at - 1].t + 1
        }
    }
}
