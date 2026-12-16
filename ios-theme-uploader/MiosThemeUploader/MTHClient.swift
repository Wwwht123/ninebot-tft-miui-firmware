import Foundation
import Darwin

struct ThemeSlot: Identifiable, Equatable {
    let id: Int
    let used: Bool
    let flags: Int
    let size: Int
    let crc32: UInt32
    let slug: String
    let title: String
}

struct ThemeCatalog: Equatable {
    let activeSlot: Int
    let activeState: Int
    let sequence: UInt32
    let slots: [ThemeSlot]
}

enum MTHError: LocalizedError {
    case invalidHost
    case connectFailed(String)
    case timeout
    case connectionClosed
    case badFrame(String)
    case status(MTHStatus)
    case ackMismatch(expected: Int, actual: Int)
    case commitUncertain(slot: Int, underlying: Error)
    case commitSlotMismatch(expected: Int, installed: Int, active: Int)
    case incompatibleABI(Int)
    case tooLarge(max: Int, actual: Int)
    case noSlot

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "请填写车机 IP，例如 192.168.49.1"
        case .connectFailed(let message):
            return "无法连接车机 16869 端口：\(message)"
        case .timeout:
            return "车机响应超时。请确认已连上车机 Wi‑Fi，并停留在仪表主界面。"
        case .connectionClosed:
            return "车机连接已断开，请刷新列表后重试。"
        case .badFrame(let message):
            return "协议帧错误：\(message)"
        case .status(let status):
            return status.localizedMessage
        case .ackMismatch(let expected, let actual):
            return "分片确认偏移异常（期望 \(expected)，实际 \(actual)）"
        case .commitUncertain(let slot, let underlying):
            return "提交阶段连接中断，槽位 #\(slot) 可能已经写入。请点“刷新列表”核对，不要立刻重复上传。底层错误：\(underlying.localizedDescription)"
        case .commitSlotMismatch(let expected, let installed, let active):
            return "车机提交槽位不一致（期望 \(expected)，installed=\(installed)，active=\(active)）"
        case .incompatibleABI(let abi):
            return "车机 NTM ABI 版本不兼容：\(abi)。请确认车机为支持主题服务的 mios-tft 固件。"
        case .tooLarge(let max, let actual):
            return "主题超过车机上限（\(actual) B / 最大 \(max) B）"
        case .noSlot:
            return "车机没有分配有效主题槽位（最多 8 个）"
        }
    }
}

struct MTHStatus: Error, LocalizedError {
    let code: Int
    let slot: Int
    let offset: Int32

    var isFatalPolicy: Bool {
        [2, 3, 6, 7].contains(code)
    }

    var errorDescription: String? {
        localizedMessage
    }

    var localizedMessage: String {
        switch code {
        case 1:
            return "车机拒绝了请求参数（BAD_REQ，offset=\(offset)）"
        case 2:
            return "车速未归零，行车安全锁已拦截写入"
        case 3:
            return "/data/mios 槽位已满（最多 8 个），请先删除旧主题"
        case 4:
            return "车机 /data 分区读写失败"
        case 5:
            return "传输 CRC32 校验失败"
        case 6:
            return "车机拒绝该主题包（NTM1 头、长度或越界校验未通过）"
        case 7:
            return "车机正在升级固件，暂不能上传主题"
        default:
            return "车机返回错误状态 \(code)"
        }
    }
}

private struct MTHResponse {
    let raw: Data

    var slot: Int { Int(raw[6]) }
    var status: Int { Int(raw[7]) }
    var offset: Int32 { raw.int32LE(at: 12) }
    var length: Int32 { raw.int32LE(at: 16) }
    var crc32: UInt32 { raw.uint32LE(at: 20) }
}

private protocol MTHTransport: AnyObject {
    func exchange(
        opcode: UInt8,
        slot: UInt8,
        requestID: UInt32,
        offset: Int32,
        length: Int32,
        crc32: UInt32,
        payload: Data?,
        timeoutMs: Int32
    ) throws -> MTHResponse

    func close()
}

final class MTHClient {
    fileprivate static let magic: UInt32 = 0x3148544D // "MTH1"
    fileprivate static let port: UInt16 = 16869
    private static let chunkBytes = 384

    let host: String
    private var requestCounter: UInt32

    init(host: String) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requestCounter = UInt32.random(in: 1...UInt32.max / 2)
    }

    private func nextRequestID() -> UInt32 {
        requestCounter &+= 1
        return requestCounter
    }

    // MARK: - Public API

    func testConnection() throws {
        let transport = try openTransport()
        defer { transport.close() }
        _ = try hello(transport)
    }

    func fetchCatalog() throws -> ThemeCatalog {
        let transport = try openTransport()
        defer { transport.close() }
        _ = try hello(transport)
        return try listCatalog(transport)
    }

    func upload(
        _ theme: NTMTheme,
        data: Data,
        force: Bool = true,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> Int {
        let transport = try openTransport()
        defer { transport.close() }

        let hello = try self.hello(transport)
        let maxBytes = Int(hello.offset)
        let abi = Int(hello.length)
        guard abi == 1 else { throw MTHError.incompatibleABI(abi) }
        if maxBytes > 0, theme.totalBytes > maxBytes {
            throw MTHError.tooLarge(max: maxBytes, actual: theme.totalBytes)
        }

        progress(0, theme.totalBytes, "分配 /data/mios 槽位…")
        let begin = try exchange(
            transport,
            opcode: 16,
            slot: force ? 1 : 0,
            offset: 0,
            length: Int32(theme.totalBytes),
            crc32: theme.fullCRC32,
            payload: theme.slugBytes20,
            timeoutMs: 10_000
        )
        let slot = begin.slot
        guard slot >= 0, slot < 8 else { throw MTHError.noSlot }

        var offset = 0
        var chunkRetries = 0

        while offset < theme.totalBytes {
            let end = min(offset + Self.chunkBytes, theme.totalBytes)
            let chunk = data.subdata(in: offset..<end)
            let chunkCRC = CRC32.checksum(chunk)

            do {
                let response = try exchange(
                    transport,
                    opcode: 17,
                    slot: UInt8(slot),
                    offset: Int32(offset),
                    length: Int32(chunk.count),
                    crc32: chunkCRC,
                    payload: chunk,
                    timeoutMs: 10_000
                )

                let acknowledged = Int(response.offset)
                guard response.slot == slot,
                      acknowledged >= end,
                      acknowledged <= theme.totalBytes else {
                    throw MTHError.ackMismatch(expected: end, actual: acknowledged)
                }

                offset = acknowledged
                chunkRetries = 0
                progress(offset, theme.totalBytes, "上传主题「\(theme.title)」到槽位 #\(slot)")
            } catch let error as MTHStatus {
                if error.isFatalPolicy { throw MTHError.status(error) }

                if error.code == 1,
                   error.offset >= 0,
                   error.offset <= theme.totalBytes,
                   Int(error.offset) != offset {
                    offset = Int(error.offset)
                    chunkRetries = 0
                    progress(offset, theme.totalBytes, "按车机确认偏移续传…")
                    continue
                }

                chunkRetries += 1
                if chunkRetries > 6 { throw MTHError.status(error) }
                progress(offset, theme.totalBytes, "分片校验失败，重试 \(chunkRetries)/6…")
            } catch {
                chunkRetries += 1
                if chunkRetries > 6 { throw error }
                progress(offset, theme.totalBytes, "链路波动，重试 \(chunkRetries)/6…")
            }
        }

        progress(theme.totalBytes, theme.totalBytes, "写入 Flash 并执行整包 CRC32 校验…")
        let commit: MTHResponse
        do {
            commit = try exchange(
                transport,
                opcode: 18,
                slot: UInt8(slot),
                offset: 0,
                length: 0,
                crc32: theme.fullCRC32,
                payload: nil,
                timeoutMs: 20_000
            )
        } catch {
            throw MTHError.commitUncertain(slot: slot, underlying: error)
        }

        let installedSlot = Int(commit.offset)
        let activeSlot = commit.slot
        guard installedSlot == slot, (!force || activeSlot == slot) else {
            throw MTHError.commitSlotMismatch(
                expected: slot,
                installed: installedSlot,
                active: activeSlot
            )
        }

        progress(theme.totalBytes, theme.totalBytes, "上传完成，车机正在应用主题…")
        return force ? activeSlot : installedSlot
    }

    func select(slot: Int) throws {
        let transport = try openTransport()
        defer { transport.close() }
        _ = try hello(transport)
        _ = try exchange(
            transport,
            opcode: 32,
            slot: UInt8(slot),
            offset: 0,
            length: 0,
            crc32: 0,
            payload: nil,
            timeoutMs: 15_000
        )
    }

    func delete(slot: Int) throws {
        let transport = try openTransport()
        defer { transport.close() }
        _ = try hello(transport)
        _ = try exchange(
            transport,
            opcode: 33,
            slot: UInt8(slot),
            offset: 0,
            length: 0,
            crc32: 0,
            payload: nil,
            timeoutMs: 15_000
        )
    }

    // MARK: - Protocol

    @discardableResult
    private func hello(_ transport: MTHTransport) throws -> MTHResponse {
        try exchange(
            transport,
            opcode: 1,
            slot: 0,
            offset: 0,
            length: 0,
            crc32: 0,
            payload: nil,
            timeoutMs: 5_000
        )
    }

    private func listCatalog(_ transport: MTHTransport) throws -> ThemeCatalog {
        let response = try exchange(
            transport,
            opcode: 2,
            slot: 0,
            offset: 0,
            length: 0,
            crc32: 0,
            payload: nil,
            timeoutMs: 8_000
        )
        let data = response.raw
        guard data.count >= 536 else {
            throw MTHError.badFrame("目录长度不足：\(data.count) B")
        }

        let activeSlot = Int(data[6])
        let activeState = Int(data.uint32LE(at: 12) & 0xFF)
        let sequence = data.uint32LE(at: 20)

        var slots: [ThemeSlot] = []
        for index in 0..<8 {
            let base = 24 + index * 64
            let used = data[base] != 0
            let flags = Int(data[base + 1])
            let size = Int(data.int32LE(at: base + 4))
            let crc = data.uint32LE(at: base + 8)
            let slug = data.fixedCString(at: base + 12, length: 20) ?? ""
            let title = data.fixedCString(at: base + 32, length: 32)
                ?? (slug.isEmpty ? "slot_\(index)" : slug)

            slots.append(
                ThemeSlot(
                    id: index,
                    used: used,
                    flags: flags,
                    size: size,
                    crc32: crc,
                    slug: slug,
                    title: title
                )
            )
        }

        return ThemeCatalog(
            activeSlot: activeSlot,
            activeState: activeState,
            sequence: sequence,
            slots: slots
        )
    }

    private func exchange(
        _ transport: MTHTransport,
        opcode: UInt8,
        slot: UInt8,
        offset: Int32,
        length: Int32,
        crc32: UInt32,
        payload: Data?,
        timeoutMs: Int32
    ) throws -> MTHResponse {
        let requestID = nextRequestID()
        return try transport.exchange(
            opcode: opcode,
            slot: slot,
            requestID: requestID,
            offset: offset,
            length: length,
            crc32: crc32,
            payload: payload,
            timeoutMs: timeoutMs
        )
    }

    fileprivate static func buildPacket(
        opcode: UInt8,
        slot: UInt8,
        requestID: UInt32,
        offset: Int32,
        length: Int32,
        crc32: UInt32,
        payload: Data?
    ) -> Data {
        var packet = Data(capacity: 24 + (payload?.count ?? 0))
        packet.appendLE(magic)
        packet.appendLE(UInt8(1))
        packet.appendLE(opcode)
        packet.appendLE(slot)
        packet.appendLE(UInt8(0)) // request flags
        packet.appendLE(requestID)
        packet.appendLE(offset)
        packet.appendLE(length)
        packet.appendLE(crc32)
        if let payload, !payload.isEmpty {
            packet.append(payload)
        }
        return packet
    }

    fileprivate static func parse(
        _ data: Data,
        expectedOpcode: UInt8,
        requestID: UInt32
    ) throws -> MTHResponse {
        guard data.count >= 24 else {
            throw MTHError.badFrame("响应长度 \(data.count) < 24")
        }
        guard data.uint32LE(at: 0) == magic,
              data[4] == 1,
              data[5] == (expectedOpcode | 0x80),
              data.uint32LE(at: 8) == requestID else {
            throw MTHError.badFrame("响应头不匹配")
        }

        let response = MTHResponse(raw: data)
        if response.status != 0 {
            throw MTHStatus(
                code: response.status,
                slot: response.slot,
                offset: response.offset
            )
        }
        return response
    }

    // MARK: - Socket setup

    private func openTransport() throws -> MTHTransport {
        guard !host.isEmpty else { throw MTHError.invalidHost }

        do {
            let fd = try openTCPFD(timeoutMs: 3_000)
            let tcp = TCPTransport(fd: fd)
            do {
                _ = try tcp.exchange(
                    opcode: 1,
                    slot: 0,
                    requestID: nextRequestID(),
                    offset: 0,
                    length: 0,
                    crc32: 0,
                    payload: nil,
                    timeoutMs: 5_000
                )
                return tcp
            } catch {
                tcp.close()
                throw error
            }
        } catch {
            // TCP 不通时继续尝试 UDP。
        }

        let udp = try UDPTransport(host: host)
        do {
            _ = try udp.exchange(
                opcode: 1,
                slot: 0,
                requestID: nextRequestID(),
                offset: 0,
                length: 0,
                crc32: 0,
                payload: nil,
                timeoutMs: 2_000
            )
            return udp
        } catch {
            udp.close()
            throw MTHError.connectFailed(error.localizedDescription)
        }
    }

    private func makeSockaddr() throws -> (sockaddr, socklen_t) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.port.bigEndian

        let result = withUnsafeMutablePointer(to: &address.sin_addr) {
            inet_pton(AF_INET, host, $0)
        }
        guard result == 1 else { throw MTHError.invalidHost }

        let sa = withUnsafePointer(to: &address) { pointer -> sockaddr in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0.pointee }
        }
        return (sa, socklen_t(MemoryLayout<sockaddr_in>.size))
    }

    private func openTCPFD(timeoutMs: Int32) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MTHError.connectFailed(String(cString: strerror(errno)))
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let (address, length) = try makeSockaddr()
        let connectResult = withUnsafePointer(to: address) { saPointer in
            connect(fd, saPointer, length)
        }

        if connectResult != 0, errno != EINPROGRESS {
            let message = String(cString: strerror(errno))
            Darwin.close(fd)
            throw MTHError.connectFailed(message)
        }

        if connectResult != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pollResult = poll(&pfd, 1, timeoutMs)
            if pollResult <= 0 {
                Darwin.close(fd)
                throw MTHError.timeout
            }

            var socketError: Int32 = 0
            var optionLength = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &optionLength)
            if socketError != 0 {
                Darwin.close(fd)
                throw MTHError.connectFailed(String(cString: strerror(socketError)))
            }
        }

        _ = fcntl(fd, F_SETFL, flags)
        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    fileprivate static func setReceiveTimeout(_ fd: Int32, _ timeoutMs: Int32) {
        var timeout = timeval(
            tv_sec: Int(timeoutMs / 1000),
            tv_usec: Int32((timeoutMs % 1000) * 1000)
        )
        setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    fileprivate static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var pointer = base
            var remaining = data.count
            while remaining > 0 {
                let sent = send(fd, pointer, remaining, 0)
                if sent > 0 {
                    pointer = pointer.advanced(by: sent)
                    remaining -= sent
                } else if errno == EINTR {
                    continue
                } else {
                    throw MTHError.connectionClosed
                }
            }
        }
    }

    fileprivate static func readAll(fd: Int32, count: Int) throws -> Data {
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var pointer = base
            var remaining = count
            while remaining > 0 {
                let received = recv(fd, pointer, remaining, 0)
                if received > 0 {
                    pointer = pointer.advanced(by: received)
                    remaining -= received
                } else if received == 0 {
                    throw MTHError.connectionClosed
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw MTHError.timeout
                } else {
                    throw MTHError.connectionClosed
                }
            }
        }
        return result
    }
}

private final class TCPTransport: MTHTransport {
    private let fd: Int32

    init(fd: Int32) {
        self.fd = fd
    }

    func exchange(
        opcode: UInt8,
        slot: UInt8,
        requestID: UInt32,
        offset: Int32,
        length: Int32,
        crc32: UInt32,
        payload: Data?,
        timeoutMs: Int32
    ) throws -> MTHResponse {
        MTHClient.setReceiveTimeout(fd, timeoutMs)

        let packet = MTHClient.buildPacket(
            opcode: opcode,
            slot: slot,
            requestID: requestID,
            offset: offset,
            length: length,
            crc32: crc32,
            payload: payload
        )

        var frame = Data(capacity: packet.count + 4)
        frame.appendLE(UInt32(packet.count))
        frame.append(packet)
        try MTHClient.writeAll(fd: fd, data: frame)

        let lengthHeader = try MTHClient.readAll(fd: fd, count: 4)
        let responseLength = Int(lengthHeader.uint32LE(at: 0))
        guard responseLength >= 24, responseLength <= 1_048_576 else {
            throw MTHError.badFrame("TCP 返回长度异常：\(responseLength)")
        }

        let body = try MTHClient.readAll(fd: fd, count: responseLength)
        return try MTHClient.parse(body, expectedOpcode: opcode, requestID: requestID)
    }

    func close() {
        Darwin.close(fd)
    }
}

private final class UDPTransport: MTHTransport {
    private let fd: Int32
    private let address: sockaddr
    private let addressLength: socklen_t

    init(host: String) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw MTHError.connectFailed(String(cString: strerror(errno)))
        }

        var addressIn = sockaddr_in()
        addressIn.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addressIn.sin_family = sa_family_t(AF_INET)
        addressIn.sin_port = MTHClient.port.bigEndian
        let result = withUnsafeMutablePointer(to: &addressIn.sin_addr) {
            inet_pton(AF_INET, host, $0)
        }
        guard result == 1 else {
            Darwin.close(fd)
            throw MTHError.invalidHost
        }

        address = withUnsafePointer(to: &addressIn) { pointer -> sockaddr in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0.pointee }
        }
        addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)

        let connectResult = withUnsafePointer(to: address) { saPointer in
            connect(fd, saPointer, addressLength)
        }
        guard connectResult == 0 else {
            let message = String(cString: strerror(errno))
            Darwin.close(fd)
            throw MTHError.connectFailed(message)
        }
    }

    func exchange(
        opcode: UInt8,
        slot: UInt8,
        requestID: UInt32,
        offset: Int32,
        length: Int32,
        crc32: UInt32,
        payload: Data?,
        timeoutMs: Int32
    ) throws -> MTHResponse {
        let packet = MTHClient.buildPacket(
            opcode: opcode,
            slot: slot,
            requestID: requestID,
            offset: offset,
            length: length,
            crc32: crc32,
            payload: payload
        )

        let retries = opcode == 18 ? 5 : 3
        var lastError: Error?

        for _ in 0..<retries {
            MTHClient.setReceiveTimeout(fd, timeoutMs)
            do {
                try packet.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    let sent = send(fd, base, packet.count, 0)
                    if sent <= 0 { throw MTHError.connectionClosed }
                }

                let bufferCapacity = 1200
                var buffer = Data(count: bufferCapacity)
                let received = try buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                    guard let base = rawBuffer.baseAddress else { return -1 }
                    let count = recv(fd, base, bufferCapacity, 0)
                    if count < 0 {
                        if errno == EAGAIN || errno == EWOULDBLOCK { throw MTHError.timeout }
                        if errno == EINTR { throw MTHError.timeout }
                        throw MTHError.connectionClosed
                    }
                    return count
                }

                if received >= 24 {
                    let responseData = buffer.prefix(received)
                    if responseData.uint32LE(at: 0) == MTHClient.magic,
                       responseData[4] == 1,
                       responseData[5] == (opcode | 0x80),
                       responseData.uint32LE(at: 8) == requestID {
                        return try MTHClient.parse(
                            Data(responseData),
                            expectedOpcode: opcode,
                            requestID: requestID
                        )
                    }
                }
            } catch {
                lastError = error
            }
        }

        throw lastError ?? MTHError.timeout
    }

    func close() {
        Darwin.close(fd)
    }
}
