import Foundation
import Compression

/// 极简 ZIP 读取器（只支持车机固件包用到的 stored / deflate 两种方式）。
/// 固件包是 `D2X5 128 字节头 + 普通 ZIP`，条目使用 local file header 顺序排列。
enum ZipReader {
    struct Entry {
        let name: String
        let data: [UInt8]
    }

    enum ZipError: LocalizedError {
        case badSignature(Int)
        case unsupportedMethod(UInt16)
        case inflateFailed(String)
        case truncated

        var errorDescription: String? {
            switch self {
            case .badSignature(let offset): return "ZIP 结构异常（offset=\(offset)）"
            case .unsupportedMethod(let method): return "不支持的 ZIP 压缩方式 \(method)"
            case .inflateFailed(let name): return "解压失败：\(name)"
            case .truncated: return "ZIP 数据被截断"
            }
        }
    }

    static func readAll(_ bytes: [UInt8], baseOffset: Int) throws -> [Entry] {
        var entries: [Entry] = []
        var offset = baseOffset
        while offset + 30 <= bytes.count {
            guard bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
                  bytes[offset + 2] == 0x03, bytes[offset + 3] == 0x04 else {
                break
            }
            let method = UInt16(bytes.leU16(offset + 8))
            let compressedSize = Int(bytes.leU32(offset + 18))
            let uncompressedSize = Int(bytes.leU32(offset + 22))
            let nameLength = Int(bytes.leU16(offset + 26))
            let extraLength = Int(bytes.leU16(offset + 28))
            guard offset + 30 + nameLength + extraLength <= bytes.count else { throw ZipError.truncated }
            let name = String(decoding: bytes.slice(offset + 30, offset + 30 + nameLength), as: UTF8.self)
            let dataStart = offset + 30 + nameLength + extraLength
            guard dataStart + compressedSize <= bytes.count else { throw ZipError.truncated }
            let raw = bytes.slice(dataStart, dataStart + compressedSize)

            switch method {
            case 0:
                entries.append(Entry(name: name, data: raw))
            case 8:
                guard let inflated = inflateZlib(raw, expectedSize: uncompressedSize) else {
                    throw ZipError.inflateFailed(name)
                }
                entries.append(Entry(name: name, data: inflated))
            default:
                throw ZipError.unsupportedMethod(method)
            }
            offset = dataStart + compressedSize
        }
        return entries
    }

    /// ZIP 里存的是裸 deflate 流（没有 zlib 头），直接用 COMPRESSION_ZLIB 解压。
    /// 先用 ZIP 头里的解压后长度做精确分配，失败再按倍数扩容。
    static func inflateZlib(_ raw: [UInt8], expectedSize: Int = 0) -> [UInt8]? {
        guard raw.count > 2 else { return nil }
        var capacity = max(expectedSize, max(raw.count * 2, 64 * 1024))
        let limit = 64 * 1024 * 1024
        var attempt = 0
        while capacity <= limit, attempt < 4 {
            attempt += 1
            var output = [UInt8](repeating: 0, count: capacity)
            let written = raw.withUnsafeBufferPointer { source in
                output.withUnsafeMutableBufferPointer { destination in
                    compression_decode_buffer(
                        destination.baseAddress!, capacity,
                        source.baseAddress!, raw.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0 {
                if expectedSize > 0 {
                    if written == expectedSize { return Array(output[0..<written]) }
                } else if written < capacity {
                    return Array(output[0..<written])
                }
            }
            capacity *= 2
        }
        return nil
    }
}
