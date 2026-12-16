import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 面向车机 16868 端口的极简阻塞式 TCP 客户端。
/// 用底层 socket 是为了精确控制「连接超时 / 读超时 / 分包」，与 Android 侧行为一致。
final class TCPSocket {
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
        hints.ai_socktype = SOCK_STREAM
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

            let flags = fcntl(descriptor, F_GETFL, 0)
            _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
            let connected = Darwin.connect(descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connected == 0 {
                if configure(descriptor: descriptor, timeout: timeout) {
                    fd = descriptor
                    return
                }
                Darwin.close(descriptor)
                lastError = "配置超时失败"
                cursor = info.pointee.ai_next
                continue
            }
            if errno != EINPROGRESS {
                lastError = String(cString: strerror(errno))
                Darwin.close(descriptor)
                cursor = info.pointee.ai_next
                continue
            }

            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pollDescriptor, 1, Int32(timeout * 1000))
            if ready <= 0 {
                Darwin.close(descriptor)
                lastError = "连接超时"
                cursor = info.pointee.ai_next
                continue
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length)
            if socketError != 0 {
                lastError = String(cString: strerror(socketError))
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
        let flags = fcntl(descriptor, F_GETFL, 0)
        guard fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) >= 0 else { return false }
        var value: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
        // 小包请求（主题 DATA 384B/片）禁用 Nagle，避免与延迟确认叠加造成长传卡顿。
        var noDelay: Int32 = 1
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        var tv = makeTimeval(timeout)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return true
    }

    func send(_ bytes: [UInt8]) throws {
        guard fd >= 0 else { throw SocketError.closed }
        var sent = 0
        while sent < bytes.count {
            let result = bytes.withUnsafeBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if result <= 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout("发送") }
                throw SocketError.sendFailed(String(cString: strerror(errno)))
            }
            sent += result
        }
    }

    /// 读一次（最多 max 字节）；超时抛错。
    func receive(maxLength: Int, timeout: TimeInterval) throws -> [UInt8] {
        guard fd >= 0 else { throw SocketError.closed }
        var tv = makeTimeval(timeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: maxLength)
        let received = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return recv(fd, base, maxLength, 0)
        }
        if received == 0 { throw SocketError.closed }
        if received < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout("等待车机响应") }
            throw SocketError.receiveFailed(String(cString: strerror(errno)))
        }
        return Array(buffer[0..<received])
    }

    private func makeTimeval(_ timeout: TimeInterval) -> timeval {
        var tv = timeval()
        tv.tv_sec = Int(timeout)
        tv.tv_usec = numericCast(Int((timeout - Double(Int(timeout))) * 1_000_000))
        return tv
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

/// 带缓冲的帧读取器：网络字节流 → Ninebot TCP 帧。
final class TCPFrameStream {
    private let socket: TCPSocket
    private var buffer: [UInt8] = []

    init(socket: TCPSocket) {
        self.socket = socket
    }

    func readFrame(timeout: TimeInterval) throws -> TCPFrame.Parsed {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let frame = TCPFrame.parse(&buffer), isOtaResponse(frame) {
                return frame
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw TCPSocket.SocketError.timeout("等待车机响应") }
            let chunk = try socket.receive(maxLength: 4096, timeout: remaining)
            buffer.append(contentsOf: chunk)
        }
    }

    private func isOtaResponse(_ frame: TCPFrame.Parsed) -> Bool {
        // 只接收 IAP 相关应答，跳过同端口上的无关遥测帧；调用方继续核对具体 cmd。
        frame.dst == NinebotCMD.appSource && (frame.cmd == 11 || (7...10).contains(frame.cmd))
    }
}
