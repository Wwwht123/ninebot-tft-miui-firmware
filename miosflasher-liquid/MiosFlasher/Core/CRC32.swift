import Foundation
import CryptoKit

/// zlib 风格 CRC32（多项式 0xEDB88320，反射），与车机 / Java CRC32 一致。
enum CRC32 {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
            }
            table[index] = value
        }
        return table
    }()

    static func compute(_ bytes: [UInt8], start: Int = 0, length: Int? = nil) -> UInt32 {
        let end = min(bytes.count, start + (length ?? bytes.count))
        var crc: UInt32 = 0xFFFF_FFFF
        var index = max(0, start)
        while index < end {
            crc = table[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8)
            index += 1
        }
        return crc ^ 0xFFFF_FFFF
    }
}

enum Digest {
    static func md5(_ bytes: [UInt8]) -> [UInt8] {
        Array(Insecure.MD5.hash(data: Data(bytes)))
    }

    static func sha256Hex(_ bytes: [UInt8]) -> String {
        Insecure.SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }
}
