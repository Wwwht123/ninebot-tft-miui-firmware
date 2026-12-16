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
    let seq: Int
    let maxThemeBytes: Int
    let slots: [ThemeSlot]

    static let empty = ThemeCatalog(activeSlot: -1, activeState: 0, seq: 0, maxThemeBytes: 0, slots: [])
}

/// MTH1 主题协议客户端（车机 16869 端口，TCP）。
/// 包结构：magic(4) | ver(1) | op(1) | slot(1) | pad(1) | reqId(4) | offset(4) | length(4) | crc32(4) | payload
/// 传输：TCP 前面加 4 字节小端长度前缀。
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
        case rejected(status: Int, op: Int, detail: Int)
        case tooLarge(Int, Int)
        case slotMismatch(Int)

        var errorDescription: String? {
            switch self {
            case .openFailed(let reason): return "无法打开主题服务：\(reason)"
            case .badResponse(let label): return "MTH1 \(label) 应答异常"
            case .rejected(let status, let op, let detail):
                return String(format: "车机拒绝主题操作（op=0x%02X, status=%d, detail=%d）", op, status, detail)
            case .tooLarge(let size, let limit): return "主题文件 \(size) 字节，超过车机允许的 \(limit) 字节"
            case .slotMismatch(let slot): return "车机返回的槽位非法（slot=\(slot)）"
            }
        }
    }

    private let socket: TCPSocket
    private var requestId = 0

    init(host: String, port: Int) throws {
        let socket = TCPSocket()
        do {
            try socket.connect(host: host, port: port, timeout: 8)
        } catch {
            throw ThemeError.openFailed(error.localizedDescription)
        }
        self.socket = socket
    }

    deinit { socket.close() }

    func close() { socket.close() }

    // MARK: - 收发

    private struct Response {
        let slot: Int
        let offset: Int
        let length: Int
        let crc32: UInt32
        let payload: [UInt8]
    }

    private func call(_ op: Op, slot: Int = 0, offset: Int = 0, length: Int = 0, crc32: UInt32 = 0, payload: [UInt8] = [], timeout: TimeInterval = 3) throws -> Response {
        requestId += 1
        let currentRequestId = requestId
        var packet: [UInt8] = []
        packet.append(contentsOf: ByteFormat.le32(ThemeClient.magic))
        packet.append(ThemeClient.version)
        packet.append(op.rawValue)
        packet.append(UInt8(slot & 0xFF))
        packet.append(0)
        packet.append(contentsOf: ByteFormat.le32(Int32(currentRequestId)))
        packet.append(contentsOf: ByteFormat.le32(Int32(offset)))
        packet.append(contentsOf: ByteFormat.le32(Int32(length)))
        packet.append(contentsOf: ByteFormat.le32(crc32))
        packet.append(contentsOf: payload)

        try socket.send(ByteFormat.le32(Int32(packet.count)) + packet)

        let lengthBytes = try readExactly(4, timeout: timeout)
        let total = Int(lengthBytes.leI32(0))
        guard total >= ThemeClient.headerSize, total <= 2 * 1024 * 1024 else {
            throw ThemeError.badResponse("包长度 \(total)")
        }
        let responseBytes = try readExactly(total, timeout: timeout)
        guard responseBytes.leU32(0) == ThemeClient.magic,
              responseBytes.u8(4) == ThemeClient.version else {
            throw ThemeError.badResponse("包头")
        }
        let responseOp = responseBytes.u8(5)
        guard responseOp == (op.rawValue | 0x80) else {
            throw ThemeError.badResponse("op=0x\(String(format: "%02X", responseOp))")
        }
        let responseRequestId = Int(responseBytes.leI32(8))
        guard responseRequestId == currentRequestId else {
            throw ThemeError.badResponse("reqId \(responseRequestId)/\(currentRequestId)")
        }
        let status = Int(responseBytes.u8(7))
        guard status == 0 else {
            throw ThemeError.rejected(status: status, op: Int(op.rawValue), detail: Int(responseBytes.leI32(12)))
        }
        return Response(
            slot: Int(responseBytes.u8(6)),
            offset: Int(responseBytes.leI32(12)),
            length: Int(responseBytes.leI32(16)),
            crc32: responseBytes.leU32(20),
            payload: responseBytes.slice(ThemeClient.headerSize, responseBytes.count)
        )
    }

    private func readExactly(_ count: Int, timeout: TimeInterval) throws -> [UInt8] {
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

    // MARK: - 业务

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
            seq: Int(response.crc32),
            maxThemeBytes: maxThemeBytes,
            slots: slots
        )
    }

    @discardableResult
    func select(slot: Int) throws -> Int {
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        let response = try call(.select, slot: slot, timeout: 8)
        return response.slot
    }

    @discardableResult
    func delete(slot: Int) throws -> Int {
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        let response = try call(.delete, slot: slot, timeout: 8)
        return response.slot
    }

    /// 上传：BEGIN(slug) → DATA(384B/片) → COMMIT（可选立即切换）。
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
        let begin = try call(
            .begin,
            slot: activateNow ? 1 : 0,
            offset: 0,
            length: totalBytes,
            crc32: fullCRC,
            payload: theme.slugBytes20,
            timeout: 8
        )
        let slot = begin.slot
        guard slot >= 0, slot < ThemeClient.maxSlots else { throw ThemeError.slotMismatch(slot) }
        var committed = false
        defer {
            if !committed { try? call(.abort, slot: slot, timeout: 3) }
        }
        log("已分配槽位 #\(slot)，开始上传「\(theme.title)」（\(totalBytes) 字节）")

        var offset = 0
        var retries = 0
        while offset < totalBytes {
            let end = min(offset + ThemeClient.chunkSize, totalBytes)
            let chunk = theme.bytes.slice(offset, end)
            let response = try call(
                .data,
                slot: slot,
                offset: offset,
                length: chunk.count,
                crc32: CRC32.compute(chunk),
                payload: chunk,
                timeout: 8
            )
            guard response.offset > offset, response.offset <= end else {
                retries += 1
                if retries > 5 { throw ThemeError.badResponse("分片确认偏移 \(response.offset)") }
                log("分片确认偏移异常（\(response.offset)，本次 \(offset)…\(end)），重试第 \(retries)/5 次")
                continue
            }
            if response.offset < end {
                log("车机确认部分分片：\(offset)…\(response.offset)，从下一片继续")
            }
            offset = response.offset
            retries = 0
            progress(Double(offset) / Double(totalBytes))
            if offset % (ThemeClient.chunkSize * 8) == 0 || offset == totalBytes {
                log(String(format: "主题上传 %ld/%ld 字节 (%.1f%%)", offset, totalBytes, Double(offset) / Double(totalBytes) * 100))
            }
        }

        let commit = try call(.commit, slot: slot, offset: 0, length: 0, crc32: fullCRC, timeout: 14)
        committed = true
        guard commit.offset == slot, (!activateNow || commit.slot == slot) else {
            throw ThemeError.badResponse("提交确认 slot=\(commit.slot), offset=\(commit.offset), 期望 \(slot)")
        }
        let installed = activateNow ? commit.slot : commit.offset
        if activateNow {
            log("主题「\(theme.title)」已提交并切换显示，槽位 #\(installed)")
        } else {
            log("主题「\(theme.title)」已提交，安装槽位 #\(installed)")
        }
        return installed
    }
}
