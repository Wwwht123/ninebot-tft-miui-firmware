import Foundation

/// Ninebot 明文帧：5A A5 | len | src | dst | cmd | index | payload...
/// len 只表示 payload 长度；整帧长度 = 7 + payload.count。
struct NinebotFrame {
    var src: UInt8
    var dst: UInt8
    var cmd: UInt8
    var index: UInt8
    var payload: [UInt8]

    static let header0: UInt8 = 0x5A
    static let header1: UInt8 = 0xA5

    var encoded: [UInt8] {
        var frame: [UInt8] = [NinebotFrame.header0, NinebotFrame.header1, UInt8(payload.count & 0xFF), src, dst, cmd, index]
        frame.append(contentsOf: payload)
        return frame
    }

    init(src: UInt8, dst: UInt8, cmd: UInt8, index: UInt8, payload: [UInt8] = []) {
        self.src = src
        self.dst = dst
        self.cmd = cmd
        self.index = index
        self.payload = payload
    }

    /// 从明文帧解析（长度必须与 len 字段自洽）。
    init?(plain: [UInt8]) {
        guard plain.count >= 7, plain[0] == NinebotFrame.header0, plain[1] == NinebotFrame.header1 else { return nil }
        let payloadLength = Int(plain[2])
        guard plain.count == payloadLength + 7 else { return nil }
        self.src = plain[3]
        self.dst = plain[4]
        self.cmd = plain[5]
        self.index = plain[6]
        self.payload = plain.slice(7, payloadLength + 7)
    }
}

enum NinebotCMD {
    static let read: UInt8 = 1
    static let readResponse: UInt8 = 4
    static let write: UInt8 = 2
    static let writeResponse: UInt8 = 5
    static let writeNoResponse: UInt8 = 3
    static let appSource: UInt8 = 62 // 0x3E：手机端
}

enum BoardID {
    static let dashboard: UInt8 = 1 // DIS，车型/中控
    static let tft: UInt8 = 35   // 0x23：彩色仪表
}

enum Checksum {
    /// 累加后取反，返回 16 位补码校验（协议里 TCP 帧用）。
    static func sum16(_ buffer: [UInt8], _ start: Int, _ endExclusive: Int) -> Int {
        var total = 0
        var index = start
        while index < endExclusive {
            total &+= Int(buffer[index])
            index += 1
        }
        return (~total) & 0xFFFF
    }

    /// 整包 IAP 校验：字节累加后取反（32 位，可为负数）。
    static func iapCrc(_ data: [UInt8]) -> Int32 {
        var total: Int32 = 0
        for byte in data { total = total &+ Int32(byte) }
        return ~total
    }
}

/// TCP（Wi-Fi OTA / 主题）上的明文帧：头部 7 字节 + payload + 2 字节小端校验。
enum TCPFrame {
    static func build(dst: UInt8, cmd: UInt8, index: UInt8, payload: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [NinebotFrame.header0, NinebotFrame.header1, UInt8(payload.count & 0xFF), NinebotCMD.appSource, dst, cmd, index]
        frame.append(contentsOf: payload)
        let crc = Checksum.sum16(frame, 2, payload.count + 7)
        frame.append(UInt8(crc & 0xFF))
        frame.append(UInt8((crc >> 8) & 0xFF))
        return frame
    }

    struct Parsed {
        let src: UInt8
        let dst: UInt8
        let cmd: UInt8
        let index: UInt8
        let payload: [UInt8]
    }

    /// 从缓冲区头部尝试弹出一帧；数据不足返回 nil，同时通过 `consumed` 告知调用方丢弃多少字节。
    static func parse(_ buffer: inout [UInt8]) -> Parsed? {
        var pos = 0
        while pos + 2 < buffer.count {
            if buffer[pos] == NinebotFrame.header0 && buffer[pos + 1] == NinebotFrame.header1 {
                if pos + 3 > buffer.count { break }
                let payloadLength = Int(buffer[pos + 2])
                let total = payloadLength + 9
                if payloadLength > 240 {
                    pos += 1
                    continue
                }
                if pos + total > buffer.count { break }
                let expected = Checksum.sum16(buffer, pos + 2, pos + 7 + payloadLength)
                let actual = Int(buffer[pos + 7 + payloadLength]) | (Int(buffer[pos + 8 + payloadLength]) << 8)
                if expected != actual {
                    pos += 1
                    continue
                }
                let parsed = Parsed(
                    src: buffer[pos + 3],
                    dst: buffer[pos + 4],
                    cmd: buffer[pos + 5],
                    index: buffer[pos + 6],
                    payload: buffer.slice(pos + 7, pos + 7 + payloadLength)
                )
                buffer.removeFirst(pos + total)
                return parsed
            }
            pos += 1
        }
        if pos > 0 { buffer.removeFirst(min(pos, buffer.count)) }
        return nil
    }
}
