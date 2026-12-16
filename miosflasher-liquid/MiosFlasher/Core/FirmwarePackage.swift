import Foundation

/// D2X5 固件包（mios-tft / Stock 回滚包）的校验器。
/// 校验逻辑与 Android 版 `WifiTftOtaClient.validateTftOtaPackage` 保持一致：
/// 只接受明文 D2X5 头、TFT 2.5.15、完整 BES2003 A/B 四分区 + 每分区 .md5。
struct FirmwarePackage {
    static let maxBytes = 7_340_032
    static let expectedFirmwareVersion: UInt32 = 132_367 // 0x0002050F => 2.5.15
    static let expectedHeaderLength = 128
    static let packetSize = 128

    let bytes: [UInt8]
    let md5: [UInt8]
    let iapCrc: Int32
    let partSizes: [String: Int]

    var packetCount: Int { (bytes.count + FirmwarePackage.packetSize - 1) / FirmwarePackage.packetSize }

    enum ValidationError: LocalizedError {
        case tooSmall
        case tooLarge(Int)
        case notD2X5
        case encryptedHeader
        case badZipAfterHeader
        case wrongVersion(UInt32)
        case missingPart(String)
        case partTooLarge(String, Int, Int)
        case badMD5File(String)
        case partMD5Mismatch(String)
        case badBesMagic(String)
        case badA7Length(String, Int, Int)
        case xipTooSmall
        case mmuBounds(Int, Int)
        case heapConflict(Int, Int)
        case romfsMagic
        case romfsChecksum(UInt32)
        case unexpectedEntry(String)

        var errorDescription: String? {
            switch self {
            case .tooSmall: return "固件文件过小"
            case .tooLarge(let size): return "固件超过 AP 7.0 MiB 上限（\(size) B）"
            case .notD2X5: return "拒绝刷入非 D2X5 格式固件（缺少 D2X5 128 字节头部）"
            case .encryptedHeader: return "拒绝刷入加密或损坏的 D2X5 头（必须是明文 D2X5 头）"
            case .badZipAfterHeader: return "D2X5 128 字节头之后不是有效的 ZIP 归档"
            case .wrongVersion(let raw):
                return String(format: "拒绝刷入非 2.5.15 固件头（D2X5 fwVer=0x%08X != 0x0002050F）", raw)
            case .missingPart(let name): return "拒绝刷入不完整包：缺少 \(name)"
            case .partTooLarge(let name, let size, let limit):
                return "\(name) 大小越界（\(size) B，Flash 分区上限 \(limit) B）"
            case .badMD5File(let name): return "\(name).md5 必须是 16 字节原始二进制摘要"
            case .partMD5Mismatch(let name): return "\(name) 内部 MD5 校验不匹配，固件包已损坏！"
            case .badBesMagic(let name): return "\(name) 启动头或 BES 尾部魔数无效"
            case .badA7Length(let name, let header, let total):
                return "\(name) 长度头或 4 字节对齐无效（\(header)+4 != \(total)）"
            case .xipTooSmall: return "A7 XIP 镜像不完整"
            case .mmuBounds(let value, let end):
                return String(format: "拒绝刷入：A7 MMU RX 边界异常 (0x%08X，未按 4KB 对齐或超出镜像末尾 0x%08X)", value, end)
            case .heapConflict(let value, let end):
                return String(format: "拒绝刷入：A7 PSRAM 堆起点 (0x%08X) 与代码/BSS 区间 (< 0x%08X) 冲突！", value, end)
            case .romfsMagic: return "拒绝刷入：A7 内置 NSHInitVol (/etc) ROMFS 头部魔数损坏！"
            case .romfsChecksum(let value):
                return String(format: "拒绝刷入：A7 内置 NSHInitVol (/etc 字库/启动脚本) ROMFS 校验和损坏 (0x%08X != 0)", value)
            case .unexpectedEntry(let name): return "固件包包含额外或重复文件：\(name)"
            }
        }
    }

    static func validate(_ data: [UInt8]) throws -> FirmwarePackage {
        guard data.count >= 256 else { throw ValidationError.tooSmall }
        guard data.count <= maxBytes else { throw ValidationError.tooLarge(data.count) }
        guard data[0] == 0x44, data[1] == 0x32, data[2] == 0x58, data[3] == 0x35 else {
            throw ValidationError.notD2X5
        }
        let expectedMagic: [UInt8] = [17, 34, 51, 68, 85, 102, 119, 0x88]
        for (index, value) in expectedMagic.enumerated() where data[4 + index] != value {
            throw ValidationError.encryptedHeader
        }
        let headerLength = Int(data.beI32(16))
        let firmwareVersion = data.beU32(20)
        guard headerLength == expectedHeaderLength,
              data.count > 132,
              data[128] == 0x50, data[129] == 0x4B, data[130] == 0x03, data[131] == 0x04 else {
            throw ValidationError.badZipAfterHeader
        }
        guard firmwareVersion == expectedFirmwareVersion else {
            throw ValidationError.wrongVersion(firmwareVersion)
        }

        let parts: [(name: String, limit: Int)] = [
            ("nuttx_ota.bin", 524_288),
            ("nuttx_ap.bin", 2_621_440),
            ("nuttx_a7.bin", 262_144),
            ("nuttx_a7_psram_xip.bin", 4_718_592)
        ]
        var limits: [String: Int] = [:]
        for part in parts {
            limits[part.name] = part.limit
            limits[part.name + ".md5"] = 16
        }

        let entries = try ZipReader.readAll(data, baseOffset: expectedHeaderLength)
        var files: [String: [UInt8]] = [:]
        for entry in entries {
            guard let limit = limits[entry.name] else {
                throw ValidationError.unexpectedEntry(entry.name)
            }
            guard files[entry.name] == nil else {
                throw ValidationError.unexpectedEntry(entry.name)
            }
            guard entry.data.count <= limit else {
                throw ValidationError.partTooLarge(entry.name, entry.data.count, limit)
            }
            files[entry.name] = entry.data
        }

        var sizes: [String: Int] = [:]
        for part in parts {
            guard let bin = files[part.name], let md5File = files[part.name + ".md5"] else {
                throw ValidationError.missingPart(part.name)
            }
            guard bin.count >= 1024, bin.count <= part.limit else {
                throw ValidationError.partTooLarge(part.name, bin.count, part.limit)
            }
            guard md5File.count == 16 else { throw ValidationError.badMD5File(part.name) }
            guard Digest.md5(bin) == md5File else { throw ValidationError.partMD5Mismatch(part.name) }
            sizes[part.name] = bin.count
        }

        let ota = files["nuttx_ota.bin"]!
        let ap = files["nuttx_ap.bin"]!
        let a7 = files["nuttx_a7.bin"]!
        let xip = files["nuttx_a7_psram_xip.bin"]!

        guard ota.count > 4, ota[0] == 0x1C, ota[1] == 0xEC, ota[2] == 0x57, ota[3] == 0xBE, hasBesFooter(ota) else {
            throw ValidationError.badBesMagic("nuttx_ota.bin")
        }
        guard hasBesFooter(ap) else { throw ValidationError.badBesMagic("nuttx_ap.bin") }

        let a7Header = Int(a7.beI32(0))
        guard a7Header + 4 == a7.count, (a7Header & 3) == 0 else {
            throw ValidationError.badA7Length("nuttx_a7.bin", a7Header, a7.count)
        }
        guard xip.count >= 4_460_548 else { throw ValidationError.xipTooSmall }
        let xipHeader = Int(xip.beI32(0))
        guard xipHeader + 4 == xip.count, (xipHeader & 3) == 0 else {
            throw ValidationError.badA7Length("nuttx_a7_psram_xip.bin", xipHeader, xip.count)
        }

        let imageEnd = 873_463_808 + xipHeader
        let mmuRxEnd = Int(xip.leI32(1_393_436))
        let heapStart = Int(xip.leI32(87_200))
        guard (mmuRxEnd & 4095) == 0, mmuRxEnd >= 877_924_352, mmuRxEnd <= imageEnd else {
            throw ValidationError.mmuBounds(mmuRxEnd, imageEnd)
        }
        guard heapStart >= imageEnd, heapStart < 879_755_264 else {
            throw ValidationError.heapConflict(heapStart, imageEnd)
        }

        let romfsOffset = 3_429_580
        let magic: [UInt8] = [45, 114, 111, 109, 49, 102, 115, 45] // "-rom1fs-"
        guard romfsOffset + 512 <= xip.count else { throw ValidationError.romfsMagic }
        for (index, value) in magic.enumerated() where xip[romfsOffset + index] != value {
            throw ValidationError.romfsMagic
        }
        var checksum: UInt32 = 0
        var cursor = 0
        while cursor < 512 {
            checksum = checksum &+ xip.beU32(romfsOffset + cursor)
            cursor += 4
        }
        guard checksum == 0 else { throw ValidationError.romfsChecksum(checksum) }

        return FirmwarePackage(
            bytes: data,
            md5: Digest.md5(data),
            iapCrc: Checksum.iapCrc(data),
            partSizes: sizes
        )
    }

    private static func hasBesFooter(_ image: [UInt8]) -> Bool {
        guard image.count >= 16 else { return false }
        let end = image.count
        return image[end - 8] == 29 && image[end - 7] == 52 && image[end - 6] == 87 && image[end - 5] == 190
    }
}
