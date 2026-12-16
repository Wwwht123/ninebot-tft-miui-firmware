import Foundation

/// Wi-Fi OTA 刷写客户端：TCP 直连车机（默认 16868），与 Android 版 `WifiTftOtaClient.runFlash` 对齐。
struct WiFiOTAFlashClient {
    enum FlashError: LocalizedError {
        case beginRejected(Int)
        case resumeInvalid(String)
        case badAck(expected: UInt8, actual: UInt8)
        case statusFailed(Int)
        case crcRejected(Int)
        case retryExceeded

        var errorDescription: String? {
            switch self {
            case .beginRejected(let status): return "开始升级被拒绝：status=\(status)\(FlashError.statusHint(status))"
            case .resumeInvalid(let detail): return "续传索引非法 (\(detail))"
            case .badAck(let expected, let actual): return "应答帧类型异常（期望 \(expected)，收到 \(actual)）"
            case .statusFailed(let status): return "写入被拒绝：status=\(status)\(FlashError.statusHint(status))"
            case .crcRejected(let status): return "MD5/CRC 校验被拒绝：status=\(status)\(FlashError.statusHint(status))"
            case .retryExceeded: return "重传次数超限"
            }
        }

        private static func statusHint(_ status: Int) -> String {
            switch status {
            case 1: return "（固件体积超限或参数错误）"
            case 4: return "（OTA 未就绪，请重试）"
            case 5: return "（包序不连续）"
            case 6: return "（CRC 校验失败）"
            case 7: return "（D2X5 头校验失败）"
            case 8: return "（整包 MD5 校验失败，临时包已删除）"
            case 9: return "（车辆必须静止且车速为 0）"
            case 11: return "（设备拒绝进入 OTA 模式）"
            default: return ""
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
        try socket.connect(host: host, port: port, timeout: 4.5)
        defer { socket.close() }
        let stream = TCPFrameStream(socket: socket)

        // 1) BEGIN：cmd 7，统一 ACK 为 cmd 11，状态位于 index 而非 payload[0]。
        let beginPayload = ByteFormat.le32(Int32(firmware.count)) + md5
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 7, index: 0, payload: beginPayload))
        var frame = try stream.readFrame(timeout: 15)
        guard frame.cmd == 11 else { throw FlashError.badAck(expected: 11, actual: frame.cmd) }
        let beginStatus = Int(frame.index)
        guard beginStatus == 0 else { throw FlashError.beginRejected(beginStatus) }

        var responsePackCount = 1
        if frame.payload.count >= 3 {
            let value = frame.payload.leU16(1)
            if value > 0 { responsePackCount = value }
        }

        var resumeIndex = -1
        if frame.payload.count >= 7, (frame.payload[6] & 0x80) == 0 {
            resumeIndex = Int(frame.payload.leI32(3))
        }
        guard resumeIndex >= -1, resumeIndex < total else {
            throw FlashError.resumeInvalid("\(resumeIndex)/\(total)")
        }
        let startIndex = resumeIndex >= 0 ? resumeIndex + 1 : 0
        callbacks.log("BEGIN 成功（每 \(responsePackCount) 包回一次 ACK，续传索引 \(resumeIndex)，共 \(total) 包）")
        if startIndex > 0 {
            callbacks.log("从第 \(startIndex) 包继续传输")
            callbacks.progress(Double(startIndex) / Double(total), "续传：\(startIndex)/\(total) 包")
        }

        // 2) DATA：cmd 8；ACK cmd 11，重传时已确认包号位于 payload[0..3]。
        var packetIndex = startIndex
        var retries = 0
        while packetIndex < total {
            let batch = max(1, responsePackCount)
            let remainder = packetIndex % batch
            let isLast = packetIndex == total - 1
            let needAck = batch <= 1 || (packetIndex + 1) % batch == 0 || isLast

            let lower = packetIndex * batchFrameSize
            let upper = min(lower + batchFrameSize, firmware.count)
            let chunk = firmware.slice(lower, upper)
            let frameBytes = TCPFrame.build(dst: BoardID.tft, cmd: 8, index: UInt8(remainder & 0xFF), payload: chunk)
            try socket.send(frameBytes)

            if needAck {
                let ack = try stream.readFrame(timeout: 15)
                guard ack.cmd == 11 else { throw FlashError.badAck(expected: 11, actual: ack.cmd) }
                let ackStatus = Int(ack.index)
                if ackStatus == 5 {
                    let acked = ack.payload.count >= 4 ? Int(ack.payload.leI32(0)) : packetIndex - 1
                    retries += 1
                    if retries > 10 { throw FlashError.retryExceeded }
                    let nextIndex = (acked < -1 || acked >= total) ? 0 : acked + 1
                    callbacks.log("车机要求重传（已确认到第 \(acked) 包，回退至第 \(nextIndex) 包，第 \(retries)/10 次）")
                    packetIndex = nextIndex
                    continue
                }
                guard ackStatus == 0 else { throw FlashError.statusFailed(ackStatus) }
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

        // 3) CRC：cmd 9，车机在此阶段同时校验整包 MD5/CRC。
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 9, index: 0, payload: ByteFormat.le32(crc)))
        frame = try stream.readFrame(timeout: 35)
        guard frame.cmd == 11 else { throw FlashError.badAck(expected: 11, actual: frame.cmd) }
        let crcStatus = Int(frame.index)
        guard crcStatus == 0 else { throw FlashError.crcRejected(crcStatus) }
        callbacks.log("MD5 与 CRC 校验通过，车机开始写入 Flash…")
        callbacks.progress(1.0, "已完成传输")

        // 4) RESET：cmd 10。
        try socket.send(TCPFrame.build(dst: BoardID.tft, cmd: 10, index: 0, payload: [0]))
        Thread.sleep(forTimeInterval: 0.6)
        callbacks.log("已下发复位指令；请保持通电，等待四个分区写完并自动重启（约 30–60 秒）")
    }
}
