import Foundation
import Network

public struct MailConfig: Equatable {
    public let host: String
    public let port: UInt16
    public let user: String
    public let password: String

    public init?(fields: [String: Any]) {
        guard let host = fields["host"] as? String, let user = fields["user"] as? String,
              let password = fields["password"] as? String,
              let port = UInt16(String(describing: fields["port"] ?? 993)), port > 0,
              [host, user, password].allSatisfy({ !$0.isEmpty && !$0.utf8.contains(where: { $0 < 32 }) })
        else { return nil }
        self.host = host
        self.port = port
        self.user = user
        self.password = password
    }

    public var fields: [String: Any] { ["host": host, "port": Int(port), "user": user, "password": password] }
}

public enum MailBeacon {
    private static func payload(_ key: Data, _ dev: Data, _ here: [String: Any], _ context: String) -> String {
        var body = here.filter { ["name", "find", "lan", "away", "t"].contains($0.key) }
        if body["t"] == nil { body["t"] = Crypto.now() }
        return Crypto.b64(Crypto.seal(key, body, aad: Data(context.utf8) + dev))
    }

    private static func decode(_ key: Data, _ dev: Data, _ text: String, _ prefix: String, _ context: String) -> [String: Any]? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix(prefix), let data = Crypto.unb64(String(value.dropFirst(prefix.count))),
              prefix + Crypto.b64(data) == value,
              let here = Crypto.open(key, data, aad: Data(context.utf8) + dev),
              here["t"] is NSNumber, here["name"] is String, here["find"] is String,
              here["lan"] is [String], here["away"] is [String] else { return nil }
        return here
    }

    public static func encodeMailBeacon(key: Data, dev: Data, here: [String: Any]) -> String {
        "WME1:\(Crypto.b64(dev)):" + payload(key, dev, here, "wife-mail/1")
    }

    public static func decodeMailBeacon(key: Data, dev: Data, text: String) -> [String: Any]? {
        decode(key, dev, text, "WME1:\(Crypto.b64(dev)):", "wife-mail/1")
    }

    public static func encodeHereURI(key: Data, dev: Data, here: [String: Any]) -> String {
        "wife://here?v=1&d=\(Crypto.b64(dev))&p=" + payload(key, dev, here, "wife-here/1")
    }

    public static func decodeHereURI(key: Data, dev: Data, uri: String) -> [String: Any]? {
        decode(key, dev, uri, "wife://here?v=1&d=\(Crypto.b64(dev))&p=", "wife-here/1")
    }

    // 同步接口只在拨号工作队列调用，整个事务共用一个超时。
    public static func fetchLatestBeacon(config: MailConfig, dev: Data, key: Data,
                                         timeout: TimeInterval = 12) throws -> [String: Any] {
        let tls = try MailTLS(config, timeout: timeout)
        defer { tls.connection.cancel() }
        return try MailReader(send: tls.send, receive: tls.receive).fetch(config, dev: dev, key: key)
    }
}

enum MailFailure: Error { case transport, invalidResponse, rejected, missing }

final class MailReader {
    private let send: (Data) throws -> Void
    private let receive: () throws -> Data
    private var buffer = Data()
    private var sequence = 0

    init(send: @escaping (Data) throws -> Void, receive: @escaping () throws -> Data) {
        self.send = send
        self.receive = receive
    }

    private static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func drafts(_ lines: [String]) -> String {
        var fallback = "INBOX"
        for line in lines where line.uppercased().hasPrefix("* LIST (") {
            guard let end = line.range(of: ") ") else { continue }
            let flags = line[..<end.lowerBound].dropFirst(8).lowercased().split(separator: " ")
            let parts = line[end.upperBound...].split(separator: " ", maxSplits: 1)
            guard !line.utf8.contains(where: { $0 < 32 }), parts.count == 2, !flags.contains("\\noselect") else { continue }
            let name = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            if flags.contains("\\drafts") { return name }
            if ["drafts", "[gmail]/drafts"].contains(name.lowercased()) { fallback = name }
        }
        return fallback
    }

    private func more() throws {
        let chunk = try receive()
        guard !chunk.isEmpty, buffer.count + chunk.count <= 262144 else { throw MailFailure.invalidResponse }
        buffer.append(chunk)
    }

    private func line() throws -> String {
        let crlf = Data([13, 10])
        while true {
            if let end = buffer.range(of: crlf) {
                let text = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                return text
            }
            try more()
        }
    }

    // FETCH 的 literal 按字节读完，再识别标签，正文里的换行不能结束命令。
    private func command(_ request: String) throws -> (lines: [String], bodies: [String]) {
        sequence += 1
        let tag = "A\(sequence)"
        try send(Data("\(tag) \(request)\r\n".utf8))
        var lines = [String]()
        var bodies = [String]()
        while true {
            let text = try line()
            if text.hasPrefix(tag + " ") {
                guard text.uppercased().split(separator: " ").dropFirst().first == "OK" else { throw MailFailure.rejected }
                return (lines, bodies)
            }
            if text.last == "}", let start = text.lastIndex(of: "{"),
               let count = Int(text[text.index(after: start)...].dropLast()) {
                guard (0...65536).contains(count) else { throw MailFailure.invalidResponse }
                while buffer.count < count { try more() }
                let literal = String(decoding: buffer.prefix(count), as: UTF8.self)
                buffer.removeFirst(count)
                if text.uppercased().hasPrefix("* LIST ") {
                    lines.append(String(text[..<start]) + Self.quote(literal))
                } else {
                    bodies.append(literal)
                }
            } else {
                lines.append(text)
            }
        }
    }

    func fetch(_ config: MailConfig, dev: Data, key: Data) throws -> [String: Any] {
        guard try line().uppercased().hasPrefix("* OK") else { throw MailFailure.invalidResponse }
        _ = try command("LOGIN \(Self.quote(config.user)) \(Self.quote(config.password))")
        defer { _ = try? command("LOGOUT") }
        let folder = Self.drafts(try command("LIST \"\" \"*\"").lines)
        _ = try command("EXAMINE " + Self.quote(folder))
        let search = try command("SEARCH UNDELETED SUBJECT \"[WifeLink] \(Crypto.b64(dev))\"")
        let ids = search.lines.filter { $0.uppercased().hasPrefix("* SEARCH ") }
            .flatMap { $0.split(separator: " ").dropFirst(2).compactMap { Int($0) } }
        for id in ids.sorted(by: >).prefix(4) {
            let response = try command("FETCH \(id) BODY[TEXT]")
            for body in response.bodies {
                if let here = MailBeacon.decodeMailBeacon(key: key, dev: dev, text: body) { return here }
            }
        }
        throw MailFailure.missing
    }
}

// 每次回调只写一次结果，发出信号后工作队列才读取。超时后由调用者取消连接。
private final class MailResult: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    var data: Data?
    func finish(_ value: Data?) {
        data = value
        ready.signal()
    }

    func wait(_ deadline: DispatchTime) throws -> Data {
        guard ready.wait(timeout: deadline) == .success, let data else { throw MailFailure.transport }
        return data
    }
}

private final class MailTLS {
    let connection: NWConnection
    private let deadline: DispatchTime

    init(_ config: MailConfig, timeout: TimeInterval) throws {
        guard let port = NWEndpoint.Port(rawValue: config.port) else { throw MailFailure.transport }
        deadline = .now() + timeout
        connection = NWConnection(host: NWEndpoint.Host(config.host), port: port, using: .tls)
        connection.start(queue: DispatchQueue(label: "wife.imap"))
    }

    func send(_ data: Data) throws {
        let result = MailResult()
        connection.send(content: data, completion: .contentProcessed { error in
            result.finish(error == nil ? Data() : nil)
        })
        _ = try result.wait(deadline)
    }

    func receive() throws -> Data {
        let result = MailResult()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            result.finish(data)
        }
        return try result.wait(deadline)
    }
}
