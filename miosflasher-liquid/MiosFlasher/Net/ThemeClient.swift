import Foundation

/// 仪表主题槽位（车机 /data/mios 下的 8 个主题位）。
struct ThemeSlot: Identifiable {
    let slot: Int
    let used: Bool
    let flags: Int
    let size: Int
    let crc32: UInt32
    let slug: String
    let title: String

    var id: Int { slot }
}

struct ThemeCatalog {
    let activeSlot: Int
    let activeState: Int
    let seq: UInt32
    let maxThemeBytes: Int
    let slots: [ThemeSlot]

    static let empty = ThemeCatalog(activeSlot: -1, activeState: 0, seq: 0, maxThemeBytes: 0, slots: [])
}

/// MTH1 主题协议客户端（车机 16869 端口）。
/// 包结构：magic(4) | ver(1) | op(1) | slot(1) | pad(1) | reqId(4) | offset(4) | length(4) | crc32(4) | payload
/// 传输：对齐安卓 v7.0，优先 UDP 16869（原始报文），UDP 无响应时回退 TCP 16869（4 字节小端长度前缀）。
final class ThemeClient {
    static let magic: UInt32 = 0x3148_544D // "MTH1"
    static let version: UInt8 = 1
    static let headerSize = 24
    static let chunkSize = 384
    static let maxSlots = 8

    enum Op: UInt8 {
        case hello = 1
        case list = 2
        case begin = 16
        case data = 17
        case commit = 18
        case abort = 19
        case select = 32
        case delete = 33
    }

    enum ThemeError: LocalizedError {
        case openFailed(String)
        case badResponse(String)
        case rejected(status: Int, op: Int, slot: Int, detail: Int)
        case tooLarge(Int, Int)
        case slotMismatch(Int)
        case commitUncertain(Int, String)

        var errorDescription: String? {
            switch self {
            case .openFailed(let reason):
                return "无法连接主题服务：\(reason)"
            case .badResponse(let label):
                return "MTH1 \(label) 应答异常"
            case .rejected(let status, let op, let slot, let detail):
                return String(format: "车机拒绝主题操作（op=0x%02X, status=%d, slot=%d, detail=%d）", op, status, slot, detail)
            case .tooLarge(let size, let limit):
                return "主题文件 \(size) 字节，超过车机允许的 \(limit) 字节"
            case .slotMismatch(let slot):
                return "车机返回的槽位非法（slot=\(slot)）"
            case .commitUncertain(let slot, let reason):
                return "主题提交状态待确认（槽位 #\(slot)，\(reason)），请刷新主题目录核对是否已安装"
            }
        }
    }

    private enum Transport {
        case udp(UDPSocket)
        case tcp(TCPSocket)

        var isTCP: Bool {
            if case .tcp = self { return true }
            return false
        }

        func close() {
            switch self {
            case .udp(let socket): socket.close()
            case .tcp(let socket): socket.close()
            }
        }
    }

    private struct Response {
        let slot: Int
        let offset: Int
        let length: Int
        let crc32: UInt32
        let payload: [UInt8]
    }

    private var transport: Transport?
    private let host: String
    private let port: Int
    private var requestId: Int
    private var cachedHello: Response?

    init(host: String, port: Int) throws {
        self.host = host
        self.port = port
        // 随机起点避免新会话撞上 UDP 旧会话的迟到数据报；安卓 reqSeq 同样从非 0 随机值开始。
        self.requestId = Int.random(in: 1000...100_000)
        try openSession(preferTCP: false)
    }

    deinit { close() }

    func close() {
        transport?.close()
        transport = nil
        cachedHello = nil
    }

    // MARK: - 报文编解码

    private static func buildPacket(
        _ op: Op,
        slot: Int = 0,
        reqId: Int,
        offset: Int = 0,
        length: Int = 0,
        crc32: UInt32 = 0,
        payload: [UInt8] = []
    ) -> [UInt8] {
        var packet: [UInt8] = []
        packet.reserveCapacity(headerSize + payload.count)
        packet.append(contentsOf: ByteFormat.le32(ThemeClient.magic))
        packet.append(ThemeClient.version)
        packet.append(op.rawValue)
        packet.append(UInt8(slot & 0xFF))
        packet.append(0)
        packet.append(contentsOf: ByteFormat.le32(Int32(truncatingIfNeeded: reqId)))
        packet.append(contentsOf: ByteFormat.le32(UInt32(truncatingIfNeeded: offset)))
        packet.append(contentsOf: ByteFormat.le32(UInt32(truncatingIfNeeded: length)))
        packet.append(contentsOf: ByteFormat.le32(crc32))
        packet.append(contentsOf: payload)
        return packet
    }

    private static func matchesEnvelope(_ bytes: [UInt8], op: Op, reqId: Int) -> Bool {
        guard bytes.count >= headerSize else { return false }
        return bytes.leU32(0) == magic
            && bytes.u8(4) == version
            && bytes.u8(5) == (op.rawValue | 0x80)
            && Int(bytes.leI32(8)) == reqId
    }

    private static func parseResponse(_ responseBytes: [UInt8], op: Op, requestId: Int) throws -> Response {
        guard responseBytes.count >= headerSize else {
            throw ThemeError.badResponse("响应长度 \(responseBytes.count)")
        }
        let respMagic = responseBytes.leU32(0)
        let respVersion = responseBytes.u8(4)
        guard respMagic == ThemeClient.magic, respVersion == ThemeClient.version else {
            let prefix = responseBytes.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
            throw ThemeError.badResponse("包头（magic=0x\(String(format: "%08X", respMagic)), ver=\(respVersion), len=\(responseBytes.count), 前8字节 \(prefix)）")
        }
        let responseOp = responseBytes.u8(5)
        guard responseOp == (op.rawValue | 0x80) else {
            throw ThemeError.badResponse("op=0x\(String(format: "%02X", responseOp))")
        }
        let responseRequestId = Int(responseBytes.leI32(8))
        guard responseRequestId == requestId else {
            throw ThemeError.badResponse("reqId \(responseRequestId)/\(requestId)")
        }
        let status = Int(responseBytes.u8(7))
        let responseSlot = Int(responseBytes.u8(6))
        let responseOffset = Int(responseBytes.leI32(12))
        guard status == 0 else {
            throw ThemeError.rejected(status: status, op: Int(op.rawValue), slot: responseSlot, detail: responseOffset)
        }
        return Response(
            slot: responseSlot,
            offset: responseOffset,
            length: Int(responseBytes.leI32(16)),
            crc32: responseBytes.leU32(20),
            payload: responseBytes.slice(ThemeClient.headerSize, responseBytes.count)
        )
    }

    private static func isFlashOp(_ op: Op) -> Bool {
        op == .commit || op == .select || op == .delete
    }

    // MARK: - 传输层

    private static func readExactly(on socket: TCPSocket, count: Int, timeout: TimeInterval) throws -> [UInt8] {
        let deadline = Date().addingTimeInterval(timeout)
        var result: [UInt8] = []
        while result.count < count {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw TCPSocket.SocketError.timeout("等待主题服务响应") }
            let chunk = try socket.receive(maxLength: max(1, count - result.count), timeout: remaining)
            result.append(contentsOf: chunk)
        }
        return result
    }

    private static func tcpExchange(
        _ socket: TCPSocket,
        packet: [UInt8],
        op: Op,
        reqId: Int,
        timeout: TimeInterval
    ) throws -> Response {
        try socket.send(ByteFormat.le32(Int32(packet.count)) + packet)
        let lengthBytes = try readExactly(on: socket, count: 4, timeout: timeout)
        let total = Int(lengthBytes.leI32(0))
        guard total >= ThemeClient.headerSize, total <= 2 * 1024 * 1024 else {
            throw ThemeError.badResponse("包长度 \(total)")
        }
        let responseBytes = try readExactly(on: socket, count: total, timeout: timeout)
        return try parseResponse(responseBytes, op: op, requestId: reqId)
    }

    private static func udpExchange(
        _ socket: UDPSocket,
        packet: [UInt8],
        op: Op,
        reqId: Int,
        maxAttempts: Int,
        attemptTimeout: TimeInterval
    ) throws -> Response {
        var lastError: Error = ThemeError.badResponse("UDP 16869 无响应")
        for _ in 0..<maxAttempts {
            do {
                try socket.send(packet)
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            let deadline = Date().addingTimeInterval(attemptTimeout)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                do {
                    let datagram = try socket.receive(maxLength: 4096, timeout: remaining)
                    // 忽略迟到的旧 reqId / 其他 op 数据报，与安卓 udpExchangeWithReqId 一致。
                    guard ThemeClient.matchesEnvelope(datagram, op: op, reqId: reqId) else { continue }
                    return try ThemeClient.parseResponse(datagram, op: op, requestId: reqId)
                } catch let error as UDPSocket.SocketError {
                    lastError = error
                    if case .timeout = error {
                        // 本次尝试窗口结束，重新发送同一报文。
                        break
                    }
                    break
                } catch {
                    lastError = error
                    break
                }
            }
        }
        throw lastError
    }

    private func nextRequestId() -> Int {
        requestId += 1
        if requestId >= Int(Int32.max) - 16 { requestId = 1000 }
        return requestId
    }

    private func openTCPProbe() throws {
        let reqId = nextRequestId()
        let socket = TCPSocket()
        do {
            try socket.connect(host: host, port: port, timeout: 2.5)
            let packet = ThemeClient.buildPacket(.hello, reqId: reqId)
            let response = try ThemeClient.tcpExchange(socket, packet: packet, op: .hello, reqId: reqId, timeout: 3)
            transport = .tcp(socket)
            cachedHello = response
        } catch {
            socket.close()
            throw error
        }
    }

    private func openUDPProbe() throws {
        let socket = UDPSocket()
        do {
            try socket.connect(host: host, port: port, timeout: 0.8)
            let reqId = nextRequestId()
            let packet = ThemeClient.buildPacket(.hello, reqId: reqId)
            let response = try ThemeClient.udpExchange(
                socket,
                packet: packet,
                op: .hello,
                reqId: reqId,
                maxAttempts: 2,
                attemptTimeout: 0.6
            )
            transport = .udp(socket)
            cachedHello = response
        } catch {
            socket.close()
            throw error
        }
    }

    /// 对齐安卓 openSession：preferTCP=false 时先 UDP 后 TCP；重连时优先切换另一种传输。
    private func openSession(preferTCP: Bool) throws {
        transport?.close()
        transport = nil
        cachedHello = nil

        var failures: [String] = []
        if preferTCP {
            do { try openTCPProbe(); return }
            catch { failures.append("TCP \(error.localizedDescription)") }
            do { try openUDPProbe(); return }
            catch { failures.append("UDP \(error.localizedDescription)") }
        } else {
            do { try openUDPProbe(); return }
            catch { failures.append("UDP \(error.localizedDescription)") }
            do { try openTCPProbe(); return }
            catch { failures.append("TCP \(error.localizedDescription)") }
        }
        throw ThemeError.openFailed(failures.joined(separator: "；"))
    }

    /// 关闭旧连接、重新建立会话并完成 MTH1 HELLO（探测阶段已发送 HELLO）。
    private func recoverAndHello() throws {
        let previousWasTCP = transport?.isTCP ?? false
        transport?.close()
        transport = nil
        cachedHello = nil
        Thread.sleep(forTimeInterval: 0.12)
        // 安卓 reconnectSession：原 UDP 重连优先 TCP，原 TCP 重连优先 UDP。
        try openSession(preferTCP: !previousWasTCP)
        if let hello = cachedHello {
            guard hello.length == 1 else { throw ThemeError.badResponse("重连握手 ABI=\(hello.length)") }
        } else {
            throw ThemeError.badResponse("重连缺少握手响应")
        }
    }

    private func sendAbortBestEffort(slot: Int) {
        guard let transport else { return }
        let packet = ThemeClient.buildPacket(.abort, slot: slot, reqId: nextRequestId())
        switch transport {
        case .udp(let socket):
            try? socket.send(packet)
        case .tcp(let socket):
            try? socket.send(ByteFormat.le32(Int32(packet.count)) + packet)
        }
    }

    // MARK: - 收发

    private func call(
        _ op: Op,
        slot: Int = 0,
        offset: Int = 0,
        length: Int = 0,
        crc32: UInt32 = 0,
        payload: [UInt8] = [],
        timeout: TimeInterval = 3
    ) throws -> Response {
        if op == .hello, let cached = cachedHello {
            cachedHello = nil
            return cached
        }
        guard let transport else { throw ThemeError.openFailed("会话已关闭") }
        let currentRequestId = nextRequestId()
        let packet = ThemeClient.buildPacket(
            op,
            slot: slot,
            reqId: currentRequestId,
            offset: offset,
            length: length,
            crc32: crc32,
            payload: payload
        )
        switch transport {
        case .udp(let socket):
            let attemptTimeout: TimeInterval = ThemeClient.isFlashOp(op) ? 2.8 : 0.75
            return try ThemeClient.udpExchange(
                socket,
                packet: packet,
                op: op,
                reqId: currentRequestId,
                maxAttempts: 5,
                attemptTimeout: attemptTimeout
            )
        case .tcp(let socket):
            let tcpTimeout: TimeInterval
            if ThemeClient.isFlashOp(op) {
                tcpTimeout = 14
            } else {
                tcpTimeout = max(3, timeout)
            }
            return try ThemeClient.tcpExchange(socket, packet: packet, op: op, reqId: currentRequestId, timeout: tcpTimeout)
        }
    }

    // MARK: - 业务

    private func isFatalUploadError(_ error: Error) -> Bool {
        guard let themeError = error as? ThemeError else { return false }
        switch themeError {
        case .rejected(let status, _, _, _):
            return [2, 3, 6, 7].contains(status)
        case .tooLarge, .slotMismatch, .commitUncertain:
            return true
        default:
            return false
        }
    }

    /// 握手：返回车机允许的最大主题字节数与 NTM ABI 版本。
    func hello() throws -> (maxAllowed: Int, abiVersion: Int) {
        let response = try call(.hello)
        let abi = response.length
        guard abi == 1 else { throw ThemeError.badResponse("NTM ABI=\(abi)") }
        return (maxAllowed: response.offset, abiVersion: abi)
    }

    func listThemes(maxThemeBytes: Int) throws -> ThemeCatalog {
        let response = try call(.list, timeout: 8)
        guard response.length >= 512, response.payload.count >= 512 else {
            throw ThemeError.badResponse("目录长度 \(response.payload.count)")
        }
        var slots: [ThemeSlot] = []
        for index in 0..<ThemeClient.maxSlots {
            let base = index * 64
            let used = response.payload.u8(base) != 0
            let flags = Int(response.payload.u8(base + 1))
            let size = Int(response.payload.leI32(base + 4))
            let crc = response.payload.leU32(base + 8)
            let slug = response.payload.nullTerminatedString(from: base + 12, to: base + 32) ?? ""
            let title = response.payload.nullTerminatedString(from: base + 32, to: base + 64) ?? ""
            slots.append(ThemeSlot(slot: index, used: used, flags: flags, size: size, crc32: crc, slug: slug, title: title))
        }
        return ThemeCatalog(
            activeSlot: response.slot,
            activeState: response.offset & 0xFF,
            seq: response.crc32,
            maxThemeBytes: maxThemeBytes,
            slots: slots
        )
    }

    /// 切换显示主题。从目录发起时必须携带目录 seq 与槽位 CRC（对齐安卓 enforceIdentity）。
    @discardableResult
    func select(slot: Int, expectedCatalogSeq: UInt32 = 0, expectedSlotCRC32: UInt32 = 0) throws -> Int {
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        let enforce = expectedCatalogSeq != 0 || expectedSlotCRC32 != 0
        let response = try call(
            .select,
            slot: slot,
            offset: enforce ? Int(expectedCatalogSeq) : 0,
            length: enforce ? 1 : 0,
            crc32: enforce ? expectedSlotCRC32 : 0,
            timeout: 8
        )
        guard response.slot == slot else {
            throw ThemeError.badResponse("切换确认 slot=\(response.slot)，期望 \(slot)")
        }
        return response.slot
    }

    /// 删除槽位。必须携带目录 seq 与槽位 CRC，否则车机会以 status=1 拒绝。
    @discardableResult
    func delete(slot: Int, expectedCatalogSeq: UInt32, expectedSlotCRC32: UInt32) throws -> Int {
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        let response = try call(
            .delete,
            slot: slot,
            offset: Int(expectedCatalogSeq),
            length: 1,
            crc32: expectedSlotCRC32,
            timeout: 8
        )
        guard response.slot == slot else {
            throw ThemeError.badResponse("删除确认 slot=\(response.slot)，期望 \(slot)")
        }
        return response.slot
    }

    /// 上传：HELLO(探测时已缓存) → BEGIN(slug) → DATA(384B/片) → COMMIT（可选立即切换）。
    /// 对齐安卓：链路异常时重连（UDP/TCP 互换优先）、从车机确认的 offset 续传；
    /// status=1 按车机返回的 slot/offset 对齐或重新 BEGIN；status=5 重试分片；提交后不确定时用新会话核对目录。
    func upload(
        _ theme: ThemePackage,
        activateNow: Bool,
        log: @escaping (String) -> Void,
        progress: @escaping (Double) -> Void
    ) throws -> Int {
        let handshake = try hello()
        if handshake.maxAllowed > 0, theme.bytes.count > handshake.maxAllowed {
            throw ThemeError.tooLarge(theme.bytes.count, handshake.maxAllowed)
        }
        let totalBytes = theme.bytes.count
        let fullCRC = CRC32.compute(theme.bytes)

        var fullRestarts = 0
        while true {
            do {
                return try uploadOnce(
                    theme,
                    totalBytes: totalBytes,
                    fullCRC: fullCRC,
                    activateNow: activateNow,
                    log: log,
                    progress: progress
                )
            } catch {
                if isFatalUploadError(error) || fullRestarts >= 2 {
                    throw error
                }
                fullRestarts += 1
                log("上传中断（\(error.localizedDescription)），重新建立连接并从头重试（第 \(fullRestarts)/2 次）")
                var recovered = false
                for _ in 0..<2 {
                    do {
                        try recoverAndHello()
                        recovered = true
                        break
                    } catch {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                }
                if !recovered {
                    throw ThemeError.openFailed("重连车机失败；上次错误：\(error.localizedDescription)")
                }
            }
        }
    }

    private func beginUpload(
        activateNow: Bool,
        totalBytes: Int,
        fullCRC: UInt32,
        slug: [UInt8]
    ) throws -> Int {
        let begin = try call(
            .begin,
            slot: activateNow ? 1 : 0,
            offset: 0,
            length: totalBytes,
            crc32: fullCRC,
            payload: slug,
            timeout: 8
        )
        let slot = begin.slot
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        return slot
    }

    private func uploadOnce(
        _ theme: ThemePackage,
        totalBytes: Int,
        fullCRC: UInt32,
        activateNow: Bool,
        log: (String) -> Void,
        progress: (Double) -> Void
    ) throws -> Int {
        let transportName: String
        if let transport, case .udp = transport {
            transportName = "UDP 16869"
        } else {
            transportName = "TCP 16869"
        }
        log("主题服务通道：\(transportName)")

        var slot = try beginUpload(
            activateNow: activateNow,
            totalBytes: totalBytes,
            fullCRC: fullCRC,
            slug: theme.slugBytes20
        )
        var committed = false
        defer {
            if !committed { sendAbortBestEffort(slot: slot) }
        }
        log("已分配槽位 #\(slot)，开始上传「\(theme.title)」（\(totalBytes) 字节）")

        var offset = 0
        var offsetRetries = 0
        var alignmentRestarts = 0
        var sessionReconnects = 0
        while offset < totalBytes {
            let end = min(offset + ThemeClient.chunkSize, totalBytes)
            let chunk = theme.bytes.slice(offset, end)
            do {
                let response = try call(
                    .data,
                    slot: slot,
                    offset: offset,
                    length: chunk.count,
                    crc32: CRC32.compute(chunk),
                    payload: chunk,
                    timeout: 8
                )
                guard response.slot == slot, response.offset > offset, response.offset <= end else {
                    offsetRetries += 1
                    if offsetRetries > 8 {
                        throw ThemeError.badResponse("分片确认 slot=\(response.slot), offset=\(response.offset)，本次 \(offset)…\(end)")
                    }
                    log("分片确认异常（slot=\(response.slot), offset=\(response.offset)，本次 \(offset)…\(end)），第 \(offsetRetries)/8 次重试")
                    if offsetRetries >= 2 {
                        try recoverAndHello()
                    }
                    continue
                }
                if response.offset < end {
                    log("车机确认部分分片：\(offset)…\(response.offset)，从下一片继续")
                }
                offset = response.offset
                offsetRetries = 0
                alignmentRestarts = 0
                sessionReconnects = 0
                progress(Double(offset) / Double(totalBytes))
                if offset % (ThemeClient.chunkSize * 8) == 0 || offset == totalBytes {
                    log(String(format: "主题上传 %ld/%ld 字节 (%.1f%%)", offset, totalBytes, Double(offset) / Double(totalBytes) * 100))
                }
            } catch let themeError as ThemeError {
                switch themeError {
                case .rejected(let status, _, let responseSlot, let responseOffset):
                    switch status {
                    case 1:
                        // 会话失步：车机用响应 slot/offset 告诉我们真实状态。
                        if responseSlot == slot, responseOffset > offset, responseOffset <= totalBytes {
                            offset = responseOffset
                            offsetRetries = 0
                            log("车机要求从 \(offset) 字节继续上传")
                            progress(Double(offset) / Double(totalBytes))
                            continue
                        }
                        alignmentRestarts += 1
                        if alignmentRestarts > 2 { throw themeError }
                        log("上传会话失步（slot=\(responseSlot), offset=\(responseOffset)），重新发送 BEGIN 对齐（第 \(alignmentRestarts)/2 次）")
                        slot = try beginUpload(
                            activateNow: activateNow,
                            totalBytes: totalBytes,
                            fullCRC: fullCRC,
                            slug: theme.slugBytes20
                        )
                        offset = 0
                        offsetRetries = 0
                        progress(0)
                        log("已重新分配槽位 #\(slot)，从头开始传输")
                        continue

                    case 5:
                        // 分片 CRC 不一致：车机可返回已确认 offset，否则重试同一分片。
                        if responseSlot == slot, responseOffset > offset, responseOffset <= totalBytes {
                            offset = responseOffset
                            offsetRetries = 0
                            log("车机 CRC 校验后要求从 \(offset) 字节继续")
                            progress(Double(offset) / Double(totalBytes))
                            continue
                        }
                        offsetRetries += 1
                        if offsetRetries > 5 {
                            sessionReconnects += 1
                            if sessionReconnects > 24 { throw themeError }
                            log("分片校验重试 5 次仍失败，重连后续传（第 \(sessionReconnects)/24 次，从 \(offset) 字节继续）")
                            try recoverAndHello()
                            offsetRetries = 0
                        } else {
                            log("分片 CRC 校验失败（status=5），重试同一分片（第 \(offsetRetries)/5 次，offset=\(offset)）")
                        }
                        continue

                    case 4:
                        sessionReconnects += 1
                        if sessionReconnects > 24 { throw themeError }
                        log("车机报告主题写入 IO 异常（status=4），重连后续传（第 \(sessionReconnects)/24 次，从 \(offset) 字节继续）")
                        try recoverAndHello()
                        continue

                    default:
                        throw themeError
                    }

                case .tooLarge, .slotMismatch, .commitUncertain:
                    throw themeError

                default:
                    sessionReconnects += 1
                    if sessionReconnects > 24 { throw themeError }
                    log("响应异常（\(themeError.localizedDescription)），重连后续传（第 \(sessionReconnects)/24 次，从 \(offset) 字节继续）")
                    try recoverAndHello()
                }
            } catch {
                sessionReconnects += 1
                if sessionReconnects > 24 { throw error }
                log("链路中断（\(error.localizedDescription)），重连后续传（第 \(sessionReconnects)/24 次，从 \(offset) 字节继续）")
                try recoverAndHello()
            }
        }

        return try commitWithReconcile(
            slot: slot,
            totalBytes: totalBytes,
            fullCRC: fullCRC,
            activateNow: activateNow,
            themeTitle: theme.title,
            committed: &committed,
            log: log
        )
    }

    /// 用全新会话刷新目录，核对提交是否实际落盘。true=已确认，false=目录可读但未匹配，nil=无法读取目录。
    private func reconcileCommitted(
        slot: Int,
        totalBytes: Int,
        fullCRC: UInt32,
        requireActive: Bool,
        log: (String) -> Void
    ) -> Bool? {
        for attempt in 1...2 {
            do {
                let probe = try ThemeClient(host: host, port: port)
                defer { probe.close() }
                let handshake = try probe.hello()
                guard handshake.abiVersion == 1 else { return false }
                let catalog = try probe.listThemes(maxThemeBytes: handshake.maxAllowed)
                if let state = catalog.slots.first(where: { $0.slot == slot }),
                   state.used, state.crc32 == fullCRC, state.size == totalBytes,
                   !requireActive || catalog.activeSlot == slot {
                    return true
                }
                return false
            } catch {
                log("核对目录失败（第 \(attempt)/2 次）：\(error.localizedDescription)")
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.12) }
            }
        }
        return nil
    }

    private func commitWithReconcile(
        slot: Int,
        totalBytes: Int,
        fullCRC: UInt32,
        activateNow: Bool,
        themeTitle: String,
        committed: inout Bool,
        log: (String) -> Void
    ) throws -> Int {
        var commitRetries = 0
        while true {
            do {
                let commit = try call(.commit, slot: slot, offset: 0, length: 0, crc32: fullCRC, timeout: 14)
                guard commit.offset == slot, (!activateNow || commit.slot == slot) else {
                    throw ThemeError.badResponse("提交确认 slot=\(commit.slot), offset=\(commit.offset), 期望 \(slot)")
                }
                committed = true
                let installed = activateNow ? commit.slot : commit.offset
                if activateNow {
                    log("主题「\(themeTitle)」已提交并切换显示，槽位 #\(installed)")
                } else {
                    log("主题「\(themeTitle)」已提交，安装槽位 #\(installed)")
                }
                return installed
            } catch let error as ThemeError {
                // 整包 CRC 不一致（status=5）或明确致命错误：交给 upload 外层重新 BEGIN 上传或直接报错。
                if case .tooLarge = error { throw error }
                if case .slotMismatch = error { throw error }
                if case .commitUncertain = error { throw error }
                if case .rejected(let status, _, _, _) = error {
                    if status == 5 || [2, 3, 6, 7].contains(status) { throw error }
                }
                commitRetries += 1
                guard commitRetries <= 3 else {
                    throw ThemeError.commitUncertain(slot, error.localizedDescription)
                }
                log("提交响应异常（\(error.localizedDescription)），核对车机主题目录（第 \(commitRetries)/3 次）")
                switch reconcileCommitted(slot: slot, totalBytes: totalBytes, fullCRC: fullCRC, requireActive: activateNow, log: log) {
                case .some(true):
                    committed = true
                    log("核对目录确认主题「\(themeTitle)」已提交，槽位 #\(slot)")
                    return slot
                case .some(false):
                    log("目录显示尚未提交完成，准备重试提交")
                case .none:
                    log("暂时无法读取主题目录确认提交状态")
                }
                Thread.sleep(forTimeInterval: 0.15)
                if commitRetries < 3 {
                    do { try recoverAndHello() } catch { /* 下一轮提交会报错并继续核对 */ }
                }
            } catch {
                commitRetries += 1
                guard commitRetries <= 3 else {
                    throw ThemeError.commitUncertain(slot, error.localizedDescription)
                }
                log("提交阶段连接异常（\(error.localizedDescription)），核对车机主题目录（第 \(commitRetries)/3 次）")
                switch reconcileCommitted(slot: slot, totalBytes: totalBytes, fullCRC: fullCRC, requireActive: activateNow, log: log) {
                case .some(true):
                    committed = true
                    log("核对目录确认主题「\(themeTitle)」已提交，槽位 #\(slot)")
                    return slot
                case .some(false):
                    log("目录显示尚未提交完成，准备重试提交")
                case .none:
                    log("暂时无法读取主题目录确认提交状态")
                }
                Thread.sleep(forTimeInterval: 0.15)
                if commitRetries < 3 {
                    do { try recoverAndHello() } catch { /* 下一轮提交会报错并继续核对 */ }
                }
            }
        }
    }
}