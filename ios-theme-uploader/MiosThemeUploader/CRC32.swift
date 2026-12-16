import Foundation

enum CRC32 {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}

extension Data {
    func uint8(at offset: Int) -> UInt8 {
        self[startIndex + offset]
    }

    func uint16LE(at offset: Int) -> UInt16 {
        let o = startIndex + offset
        return UInt16(self[o]) | (UInt16(self[o + 1]) << 8)
    }

    func uint32LE(at offset: Int) -> UInt32 {
        let o = startIndex + offset
        return UInt32(self[o])
            | (UInt32(self[o + 1]) << 8)
            | (UInt32(self[o + 2]) << 16)
            | (UInt32(self[o + 3]) << 24)
    }

    func int32LE(at offset: Int) -> Int32 {
        Int32(bitPattern: uint32LE(at: offset))
    }

    mutating func appendLE(_ value: UInt8) {
        append(value)
    }

    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int32) {
        appendLE(UInt32(bitPattern: value))
    }

    func fixedCString(at offset: Int, length: Int) -> String? {
        let slice = self[(startIndex + offset)..<(startIndex + offset + length)]
        guard let zero = slice.firstIndex(of: 0) else { return nil }
        let bytes = self[(startIndex + offset)..<zero]
        return String(data: Data(bytes), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
