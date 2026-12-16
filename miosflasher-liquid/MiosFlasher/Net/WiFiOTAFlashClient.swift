import Foundation

/// Wi-Fi OTA 刷写客户端：TCP 直连车机（默认 16868），与 Android 版 `WifiTftOtaClient.runFlash` 等价。
struct WiFiOTAFlashClient {
    enum FlashError: LocalizedError {
        case beginRejected(Int)
        case resumeInvalid(String)
        case badAck(expected: UInt8, actual: UInt8)
        case statusFailed(Int)
        case writeRejected(String)
        case crcRejected(Int)
        case retryExceeded

        var errorDescription: String? {
            switch self {
            case .beginRejected(let count): return "开始升级被拒绝 (count=\(count))"
            case .resumeInvalid(let detail): return "续传索引非法 (\(detail))"
            case .badAck(let expected, let actual): return "应答帧类型异常（期望 \(expected)，收到 \(actual)）"
            case .statusFailed(let status): return "车机返回状态 \(status)"
            case .writeRejected(let detail): return "写入被拒绝：\(detail)"
            case .crcRejected(let status): return "CRC 校验被拒绝：status=\(status)"
            case .retryExceeded: return "重传次数超限"
            }
        }
    }

    static let batchFrameSize = 128

    struct Callbacks {
        let log: (String) -> Void
        let progress: (Double, String) -> Void
    }

    /// 阻塞执行，调用方应放在后台线程 / Task.detached。
    static func flash(host: String, port: Int, package: FirmwarePackage, callbacks: Callbacks) throws {
        let firmware = package.bytes
        let total = package.packetCount
        let md5 = package.md5
        let crc = package.iapCrc

        callbacks.log("开始升级：\(firmware.count) 字节 / \(total) 包")
        callbacks.log("MD5: \(Hex.string(md5))")
        callbacks.log(String(format: "IAP CRC: 0x%08X", UInt32(bitPattern: crc)))

        let socket = TCPSocket()
        try socket.connect(host: host, port: port, timeout: 6)
        defer { socket.close() }
        let stream = TCPFrameStream(socket: socket)

        // 1) BEGIN
        let beginPayload = ByteFormat.le32(Int32(firmware.count)) + md5
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 7, index: 0, payload: beginPayload))
        var frame = try stream.readFrame(timeout: 10)
        guard frame.cmd == 8 else { throw FlashError.badAck(expected: 8, actual: frame.cmd) }
        let status = Int(frame.payload.u8(0))
        let responsePackCount = frame.payload.count >= 3 ? max(1, frame.payload.leU16(1)) : 1
        if status != 0 {
            throw FlashError.beginRejected(responsePackCount)
        }
        callbacks.log("车机确认开始升级（每 \(responsePackCount) 包回一次 ACK）")

        if frame.payload.count >= 7, frame.payload[6] == 0 {
            let hint = Int(frame.payload.leI32(3))
            if hint > 0, hint < total {
                // 车机侧记录了上次进度；iOS 版不做断点续传，按全量重传更安全。
                callbacks.log("车机报告可续传 \(hint)/\(total) 包，仍按全量重新发送")
            }
        }
        let startIndex = 0

        // 2) 数据包
        var packetIndex = startIndex
        var retries = 0
        while packetIndex < total {
            let batch = max(1, responsePackCount)
            let remainder = packetIndex % batch
            let isLast = packetIndex == total - 1
            let needAck = batch <= 1 || (remainder + 1) % batch == 0 || isLast

            let lower = packetIndex * batchFrameSize
            let upper = min(lower + batchFrameSize, firmware.count)
            let chunk = firmware.slice(lower, upper)
            let frameBytes = TCPFrame.build(dst: BoardID.tft, cmd: 9, index: UInt8(remainder & 0xFF), payload: chunk)
            try socket.send(frameBytes)

            if needAck {
                let ack = try stream.readFrame(timeout: 15)
                guard ack.cmd == 10 else { throw FlashError.badAck(expected: 10, actual: ack.cmd) }
                let ackStatus = Int(ack.payload.u8(0))
                if ackStatus == 5 {
                    let acked = ack.payload.count >= 6 ? Int(ack.payload.leI32(2)) : packetIndex
                    retries += 1
                    if retries > 10 { throw FlashError.retryExceeded }
                    callbacks.log("车机要求重传（已确认到第 \(acked) 包，第 \(retries) 次重试）")
                    packetIndex = max(0, acked + 1)
                    continue
                }
                if ackStatus != 0 {
                    throw FlashError.statusFailed(ackStatus)
                }
                packetIndex += 1
                retries = 0
                let fraction = Double(packetIndex) / Double(total)
                callbacks.progress(fraction, "写入中：\(packetIndex)/\(total) 包")
                if packetIndex % (batch * 8) == 0 || packetIndex == total {
                    callbacks.log(String(format: "写入进度 %ld/%ld 包 (%.1f%%)", packetIndex, total, fraction * 100))
                }
            } else {
                packetIndex += 1
            }
        }

        // 3) CRC
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 7, index: 0, payload: ByteFormat.le32(crc)))
        frame = try stream.readFrame(timeout: 35)
        guard frame.cmd == 8 else { throw FlashError.badAck(expected: 8, actual: frame.cmd) }
        let crcStatus = Int(frame.payload.u8(0))
        guard crcStatus == 0 else { throw FlashError.crcRejected(crcStatus) }
        callbacks.log("CRC 校验通过，车机开始写入 Flash…")
        callbacks.progress(1.0, "已完成传输")

        // 4) RESET
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 11, index: 0, payload: [0]))
        Thread.sleep(forTimeInterval: 0.6)
        callbacks.log("已下发复位指令，仪表将重启进入新固件")
    }
}
