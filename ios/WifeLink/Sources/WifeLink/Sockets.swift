import Darwin
import Foundation

/// protocol.md 规范地址格式："1.2.3.4:5" 或 "[2001:db8::1]:5"。
public struct Endpoint: Hashable, CustomStringConvertible {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public init?(_ text: String) {
        guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else { return nil }
        self.init(host: String(text[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: port)
    }

    public var v6: Bool { host.contains(":") }
    public var isBluetoothPan: Bool { host.hasPrefix("172.20.10.") }
    public var description: String { v6 ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// 手机端双栈 UDP 套接字：处理幂等关闭防 FD 复用竞态、后台切网失效检测，以及纯 IPv6 蜂窝网 NAT64 自动合成。
final class Sockets {
    private let lock = NSLock()
    private var v4: Int32
    private var v6: Int32
    private var closed = false
    private(set) var dead = false
    var onDead: () -> Void = {}
    private let sending = DispatchQueue(label: "link-send")

    init(received: @escaping (Data, Endpoint) -> Void) {
        let four = socket(AF_INET, SOCK_DGRAM, 0)
        if four >= 0 {
            var noSigPipe: Int32 = 1
            setsockopt(four, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var any4 = sockaddr_in()
            any4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            any4.sin_family = sa_family_t(AF_INET)
            _ = withUnsafePointer(to: &any4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(four, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        let six = socket(AF_INET6, SOCK_DGRAM, 0)
        if six >= 0 {
            var noSigPipe: Int32 = 1
            setsockopt(six, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var only: Int32 = 1
            setsockopt(six, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
            var any6 = sockaddr_in6()
            any6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            any6.sin6_family = sa_family_t(AF_INET6)
            _ = withUnsafePointer(to: &any6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(six, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        v4 = four
        v6 = six
        for fd in [four, six] where fd >= 0 {
            Thread { [weak self] in self?.receiveLoop(fd, received) }.start()
        }
    }

    /// 幂等关闭套接字，防止后台唤醒重建时重复 close 误关系统复用的文件描述符（audit-1117）。
    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let fd4 = v4, fd6 = v6
        v4 = -1
        v6 = -1
        lock.unlock()
        if fd4 >= 0 { Darwin.close(fd4) }
        if fd6 >= 0 { Darwin.close(fd6) }
    }

    private func currentFDs() -> (Int32, Int32) {
        lock.lock()
        defer { lock.unlock() }
        return (v4, v6)
    }

    private func markDeadIfUnexpected() {
        var notify = false
        lock.lock()
        if !closed && !dead {
            dead = true
            notify = true
        }
        lock.unlock()
        if notify { onDead() }
    }

    /// 线程安全有序发送；在纯 IPv6 + NAT64 的 4G/5G 蜂窝网络下自动通过系统 getaddrinfo 合成 NAT64 IPv6 地址（零 STUN）。
    func send(_ data: Data, to e: Endpoint) {
        sending.async { [weak self] in
            guard let self else { return }
            let (fd4, fd6) = self.currentFDs()
            if e.v6 {
                guard fd6 >= 0 else { return }
                var a = sockaddr_in6()
                a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                a.sin6_family = sa_family_t(AF_INET6)
                a.sin6_port = e.port.bigEndian
                guard inet_pton(AF_INET6, e.host, &a.sin6_addr) == 1 else { return }
                let sent = data.withUnsafeBytes { buffer in
                    withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd6, buffer.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
                }
                if sent < 0 && (errno == EBADF || errno == ENOTCONN) { self.markDeadIfUnexpected() }
            } else {
                var sent = -1
                if fd4 >= 0 {
                    var a = sockaddr_in()
                    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    a.sin_family = sa_family_t(AF_INET)
                    a.sin_port = e.port.bigEndian
                    if inet_pton(AF_INET, e.host, &a.sin_addr) == 1 {
                        sent = data.withUnsafeBytes { buffer in
                            withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd4, buffer.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                        }
                    }
                }
                if sent < 0 && fd6 >= 0 {
                    Self.sendViaNAT64(fd6: fd6, data: data, host: e.host, port: e.port)
                }
            }
        }
    }

    private static func sendViaNAT64(fd6: Int32, data: Data, host: String, port: UInt16) {
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        hints.ai_flags = AI_DEFAULT
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return }
        defer { freeaddrinfo(first) }
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            if info.pointee.ai_family == AF_INET6, let addr = info.pointee.ai_addr {
                let len = info.pointee.ai_addrlen
                let n = data.withUnsafeBytes { buffer in
                    sendto(fd6, buffer.baseAddress, data.count, 0, addr, len)
                }
                if n >= 0 { break }
            }
            cur = info.pointee.ai_next
        }
    }

    private func receiveLoop(_ fd: Int32, _ received: (Data, Endpoint) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &buffer, buffer.count, 0, $0, &length) } }
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN { continue }
                markDeadIfUnexpected()
                return
            }
            if let from = Self.endpoint(&storage) { received(Data(buffer[0..<n]), from) }
        }
    }

    private static func endpoint(_ storage: inout sockaddr_storage) -> Endpoint? {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(storage.ss_family) {
        case AF_INET:
            return withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { a in
                var address = a.pointee.sin_addr
                inet_ntop(AF_INET, &address, &text, socklen_t(text.count))
                return Endpoint(host: String(cString: text), port: UInt16(bigEndian: a.pointee.sin_port))
            } }
        case AF_INET6:
            return withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
                var address = a.pointee.sin6_addr
                inet_ntop(AF_INET6, &address, &text, socklen_t(text.count))
                return Endpoint(host: String(cString: text), port: UInt16(bigEndian: a.pointee.sin6_port))
            } }
        default:
            return nil
        }
    }
}
