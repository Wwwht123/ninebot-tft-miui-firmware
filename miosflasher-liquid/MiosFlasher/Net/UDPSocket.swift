import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 车机主题服务 16869 端口的 UDP 客户端。
/// 安卓 v7.0 默认先走 UDP 16869（MTH1 报文不附加 4 字节 TCP 长度头），UDP 不通再回退 TCP；
/// iOS 对齐这一顺序，避免长传在车机 TCP 协议栈上中途失步。
final class UDPSocket {
    enum SocketError: LocalizedError {
        case resolveFailed(String)
        case connectFailed(String)
        case timeout(String)
        case closed
        case sendFailed(String)
        case receiveFailed(String)

        var errorDescription: String? {
            switch self {
            case .resolveFailed(let host): return "无法解析主机 \(host)"
            case .connectFailed(let reason): return "连接失败：\(reason)"
            case .timeout(let label): return "\(label) 超时"
            case .closed: return "对端已关闭连接"
            case .sendFailed(let reason): return "发送失败：\(reason)"
            case .receiveFailed(let reason): return "接收失败：\(reason)"
            }
        }
    }

    private var fd: Int32 = -1

    deinit { close() }

    func connect(host: String, port: Int, timeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_flags = 0
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = 0
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let head = result else { throw SocketError.resolveFailed(host) }
        defer { freeaddrinfo(result) }

        var cursor: UnsafeMutablePointer<addrinfo>? = head
        var lastError = "未知错误"
        while let info = cursor {
            let descriptor = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if descriptor < 0 {
                lastError = String(cString: strerror(errno))
                cursor = info.pointee.ai_next
                continue
            }
            let connected = Darwin.connect(descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connected != 0 {
                lastError = String(cString: strerror(errno))
                Darwin.close(descriptor)
                cursor = info.pointee.ai_next
                continue
            }
            if configure(descriptor: descriptor, timeout: timeout) {
                fd = descriptor
                return
            }
            Darwin.close(descriptor)
            lastError = "配置超时失败"
            cursor = info.pointee.ai_next
        }
        throw SocketError.connectFailed(lastError)
    }

    private func configure(descriptor: Int32, timeout: TimeInterval) -> Bool {
        var value: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
        var tv = makeTimeval(timeout)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return true
    }

    func send(_ bytes: [UInt8]) throws {
        guard fd >= 0 else { throw SocketError.closed }
        let sent = bytes.withUnsafeBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return Darwin.send(fd, base, bytes.count, 0)
        }
        if sent < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout("发送") }
            throw SocketError.sendFailed(String(cString: strerror(errno)))
        }
        guard sent == bytes.count else {
            throw SocketError.sendFailed("UDP 数据报未完整发送（\(sent)/\(bytes.count)）")
        }
    }

    /// 读取一个 UDP 数据报；超时抛错。
    func receive(maxLength: Int, timeout: TimeInterval) throws -> [UInt8] {
        guard fd >= 0 else { throw SocketError.closed }
        var tv = makeTimeval(timeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: maxLength)
        let received = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return recv(fd, base, maxLength, 0)
        }
        if received < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout("等待车机 UDP 响应") }
            throw SocketError.receiveFailed(String(cString: strerror(errno)))
        }
        if received == 0 { throw SocketError.closed }
        return Array(buffer[0..<received])
    }

    private func makeTimeval(_ timeout: TimeInterval) -> timeval {
        var tv = timeval()
        let clamped = max(0.001, timeout)
        tv.tv_sec = Int(clamped)
        tv.tv_usec = numericCast(Int((clamped - Double(Int(clamped))) * 1_000_000))
        return tv
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}