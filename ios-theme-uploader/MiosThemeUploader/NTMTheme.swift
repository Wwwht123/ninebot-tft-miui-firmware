import Foundation

struct NTMTheme {
    static let magic: UInt32 = 0x314D544E // "NTM1", little endian
    static let headerSize = 128
    static let maxBytes = 393_216

    let slug: String
    let slugBytes20: Data
    let title: String
    let totalBytes: Int
    let flags: UInt32
    let fullCRC32: UInt32

    init(data: Data) throws {
        guard data.count >= Self.headerSize else {
            throw NTMError.invalid("文件过小，不是有效 .ntm 主题包")
        }
        guard data.count <= Self.maxBytes else {
            throw NTMError.invalid("主题包超过 384 KB 上限")
        }
        guard data.uint32LE(at: 0) == Self.magic else {
            throw NTMError.invalid("魔数不匹配（非 NTM1 主题包）")
        }

        let hdrSize = data.uint16LE(at: 4)
        let abiVersion = data.uint16LE(at: 6)
        let totalBytes = Int(data.uint32LE(at: 8))
        let payloadCRCExpected = data.uint32LE(at: 12)
        let headerCRCExpected = data.uint32LE(at: 16)
        let width = data.uint16LE(at: 20)
        let height = data.uint16LE(at: 22)
        let flags = data.uint32LE(at: 24)

        guard hdrSize == 128, abiVersion == 1 else {
            throw NTMError.invalid("不支持的 NTM 版本：abi=\(abiVersion)")
        }
        guard totalBytes == data.count else {
            throw NTMError.invalid("文件长度不匹配（实际 \(data.count)，头部 \(totalBytes)）")
        }
        guard width == 854, height == 480 else {
            throw NTMError.invalid("分辨率不匹配（\(width)x\(height)，需要 854x480）")
        }

        var headerForCRC = Data(data.prefix(Self.headerSize))
        for i in 16..<20 { headerForCRC[i] = 0 }
        guard CRC32.checksum(headerForCRC) == headerCRCExpected else {
            throw NTMError.invalid("主题包头 CRC32 校验失败")
        }

        let payload = data.dropFirst(Self.headerSize)
        guard CRC32.checksum(payload) == payloadCRCExpected else {
            throw NTMError.invalid("主题载荷 CRC32 校验失败")
        }

        guard let slug = data.fixedCString(at: 28, length: 20), !slug.isEmpty else {
            throw NTMError.invalid("主题 slug 缺失或为空")
        }

        var slug20 = Data(count: 20)
        let slugUTF8 = Data(slug.utf8)
        let copyCount = min(19, slugUTF8.count)
        slug20.replaceSubrange(0..<copyCount, with: slugUTF8.prefix(copyCount))

        let rawTitle = data.fixedCString(at: 48, length: 32) ?? ""
        let title = rawTitle.isEmpty ? slug : rawTitle

        self.slug = slug
        self.slugBytes20 = slug20
        self.title = title
        self.totalBytes = totalBytes
        self.flags = flags
        self.fullCRC32 = CRC32.checksum(data)
    }
}

enum NTMError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}
