import Foundation

/// `.ntm` 主题包：NTM1 头 128 字节 + 负载（车机侧镜像到 /data/mios/theme）。
struct ThemePackage {
    static let magic: UInt32 = 0x314D_544E // "NTM1"
    static let abiVersion = 1
    static let headerSize = 128
    static let maxBytes = 8 * 1024 * 1024
    static let slugRange = 28..<48
    static let titleRange = 48..<80

    let bytes: [UInt8]
    let slug: String
    let title: String
    let canvasWidth: Int
    let canvasHeight: Int
    let payloadCRC: UInt32

    enum ValidationError: LocalizedError {
        case tooSmall
        case tooLarge
        case badMagic
        case badHeaderSize
        case badABI
        case badTotalSize
        case badHeaderCRC
        case badPayloadCRC
        case badSlug
        case badCanvas(Int, Int)

        var errorDescription: String? {
            switch self {
            case .tooSmall: return "主题文件过小"
            case .tooLarge: return "主题文件超过 8 MiB 上限"
            case .badMagic: return "不是 NTM1 主题包"
            case .badHeaderSize: return "NTM1 头长度异常"
            case .badABI: return "NTM1 ABI 版本不兼容"
            case .badTotalSize: return "NTM1 负载长度与头部声明不一致"
            case .badHeaderCRC: return "NTM1 头校验失败"
            case .badPayloadCRC: return "NTM1 负载 CRC32 校验失败"
            case .badSlug: return "NTM1 槽位标识（slug）非法"
            case .badCanvas(let width, let height): return "NTM1 画布尺寸 \(width)x\(height) 与仪表 854x480 不符"
            }
        }
    }

    static func validate(_ data: [UInt8]) throws -> ThemePackage {
        guard data.count >= headerSize else { throw ValidationError.tooSmall }
        guard data.count <= maxBytes else { throw ValidationError.tooLarge }
        guard data.leU32(0) == magic else { throw ValidationError.badMagic }
        guard Int(data.leU16(4)) == headerSize else { throw ValidationError.badHeaderSize }
        guard Int(data.leU16(6)) == abiVersion else { throw ValidationError.badABI }
        guard Int(data.leI32(8)) == data.count else { throw ValidationError.badTotalSize }

        let payloadCRC = data.leU32(12)
        let headerCRC = data.leU32(16)
        var header = data.slice(0, headerSize)
        header[16] = 0
        header[17] = 0
        header[18] = 0
        header[19] = 0
        guard CRC32.compute(header) == headerCRC else { throw ValidationError.badHeaderCRC }
        guard CRC32.compute(data, start: headerSize) == payloadCRC else { throw ValidationError.badPayloadCRC }

        let width = Int(data.leU16(20))
        let height = Int(data.leU16(22))
        guard width == 854, height == 480 else { throw ValidationError.badCanvas(width, height) }

        guard let slug = data.nullTerminatedString(from: slugRange.lowerBound, to: slugRange.upperBound, requireNUL: true),
              isValidSlug(slug) else {
            throw ValidationError.badSlug
        }
        let title = data.nullTerminatedString(from: titleRange.lowerBound, to: titleRange.upperBound) ?? slug

        return ThemePackage(
            bytes: data,
            slug: slug,
            title: title.isEmpty ? slug : title,
            canvasWidth: width,
            canvasHeight: height,
            payloadCRC: payloadCRC
        )
    }

    /// 车机侧只要求非空、NUL 结尾、UTF-8 不超过 19 字节（20 字节字段留 1 字节结束符）。
    private static func isValidSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty else { return false }
        return slug.utf8.count <= 19
    }

    /// 20 字节槽位标识（不足补 0），与 Android 版 BEGIN 请求体一致。
    var slugBytes20: [UInt8] {
        var field = [UInt8](repeating: 0, count: 20)
        let utf8 = Array(slug.utf8.prefix(19))
        field.replaceSubrange(0..<utf8.count, with: utf8)
        return field
    }
}
