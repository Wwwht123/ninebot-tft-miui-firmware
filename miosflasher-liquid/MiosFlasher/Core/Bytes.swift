import Foundation

/// 字节工具：十六进制、小端/大端读写、拼接。协议里所有多字节字段基本是小端。
enum Hex {
    static func bytes(_ string: String) -> [UInt8] {
        var result: [UInt8] = []
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2, limitedBy: string.endIndex) ?? string.endIndex
            let pair = String(string[index..<next])
            if let value = UInt8(pair, radix: 16) {
                result.append(value)
            }
            index = next
        }
        return result
    }

    static func string(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func string(_ bytes: ArraySlice<UInt8>) -> String {
        string(Array(bytes))
    }
}

extension Array where Element == UInt8 {
    static func concat(_ parts: [UInt8]...) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for part in parts { result.append(contentsOf: part) }
        return result
    }

    subscript(safe index: Int) -> UInt8? {
        index >= 0 && index < count ? self[index] : nil
    }

    func slice(_ start: Int, _ end: Int) -> [UInt8] {
        let lower = Swift.max(0, Swift.min(start, count))
        let upper = Swift.max(lower, Swift.min(end, count))
        return Array(self[lower..<upper])
    }

    func u8(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < count else { return 0 }
        return self[offset]
    }

    func leU16(_ offset: Int) -> Int {
        Int(u8(offset)) | (Int(u8(offset + 1)) << 8)
    }

    func leU32(_ offset: Int) -> UInt32 {
        UInt32(u8(offset))
            | (UInt32(u8(offset + 1)) << 8)
            | (UInt32(u8(offset + 2)) << 16)
            | (UInt32(u8(offset + 3)) << 24)
    }

    func leI32(_ offset: Int) -> Int32 {
        Int32(bitPattern: leU32(offset))
    }

    func beU32(_ offset: Int) -> UInt32 {
        (UInt32(u8(offset)) << 24)
            | (UInt32(u8(offset + 1)) << 16)
            | (UInt32(u8(offset + 2)) << 8)
            | UInt32(u8(offset + 3))
    }

    func beI32(_ offset: Int) -> Int32 {
        Int32(bitPattern: beU32(offset))
    }

    /// 取出以 NUL 结尾的字符串（不要求一定有 NUL，缺省时取全部并 trim）。
    func nullTerminatedString(from start: Int, to end: Int, requireNUL: Bool = false) -> String? {
        guard start < end, start < count else { return requireNUL ? nil : "" }
        let upper = Swift.min(end, count)
        var stop = -1
        var index = start
        while index < upper {
            if self[index] == 0 { stop = index; break }
            index += 1
        }
        if stop < 0 {
            if requireNUL { return nil }
            stop = upper
        }
        let text = String(decoding: self[start..<stop], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if requireNUL && text.isEmpty { return nil }
        return text
    }
}

enum ByteFormat {
    static func le16(_ value: Int) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    static func le32(_ value: Int32) -> [UInt8] {
        let v = UInt32(bitPattern: value)
        return [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    static func le32(_ value: UInt32) -> [UInt8] { le32(Int32(bitPattern: value)) }
}
