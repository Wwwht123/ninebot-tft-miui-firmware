import Foundation
import CommonCrypto
import CryptoKit

enum CryptoError: LocalizedError {
    case aesFailed(Int32)
    case badFrame
    case notInitialized
    case sessionMissing
    case counterOutOfRange
    case badLength(String)

    var errorDescription: String? {
        switch self {
        case .aesFailed(let status): return "AES 运算失败 (status=\(status))"
        case .badFrame: return "无效的 Ninebot 明文帧"
        case .notInitialized: return "Encryption2 尚未初始化"
        case .sessionMissing: return "Encryption2 会话尚未建立"
        case .counterOutOfRange: return "Encryption2 计数器越界"
        case .badLength(let label): return "\(label) 必须是 16 字节"
        }
    }
}

enum AESECB {
    /// 单块 AES-ECB 加密（协议只用到 16 字节整块，无填充）。
    static func encrypt(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        guard block.count == 16 else { throw CryptoError.aesFailed(-1) }
        var output = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status: CCCryptorStatus = block.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { out in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    key, key.count, nil,
                    input.baseAddress, block.count,
                    out.baseAddress, 16,
                    &moved
                )
            }
        }
        guard status == kCCSuccess, moved == 16 else { throw CryptoError.aesFailed(status) }
        return output
    }

    static func key(fromDigest digest: [UInt8]) -> [UInt8] {
        Array(digest.prefix(16))
    }
}

/// Ninebot Encryption2：九号车机 BLE 的会话加密。
/// 结构：3 字节帧头 + 加密后的 body + 4 字节 MAC + 2 字节计数器（小端序放在末尾）。
final class NinebotEncryption2 {
    /// 固件里硬编码的常量，参与初始掩码推导。
    static let apkConstant: [UInt8] = Hex.bytes("97CFB802844143DE56002B3B34780A5D")

    private let first16: [UInt8]
    private let fallbackPassword: [UInt8]
    private let initialMask: [UInt8]
    private var sessionKey: [UInt8]?
    private var authParameter: [UInt8]?

    init(bluetoothName: String) throws {
        let ascii = NinebotEncryption2.asciiBytes(bluetoothName)
        var head = [UInt8](repeating: 0, count: 16)
        let copied = min(16, ascii.count)
        if copied > 0 { head.replaceSubrange(0..<copied, with: ascii[0..<copied]) }
        self.first16 = head
        self.fallbackPassword = ascii.count > 16 ? Array(ascii.suffix(16)) : head

        let digest = Insecure.SHA1.hash(data: Data(head + NinebotEncryption2.apkConstant))
        let key = AESECB.key(fromDigest: Array(digest))
        self.initialMask = try AESECB.encrypt(key: key, block: NinebotEncryption2.apkConstant)
    }

    func establish(password16: [UInt8], auth16: [UInt8]) throws {
        guard password16.count == 16 else { throw CryptoError.badLength("password") }
        guard auth16.count == 16 else { throw CryptoError.badLength("auth") }
        let digest = Insecure.SHA1.hash(data: Data(password16 + auth16))
        self.sessionKey = AESECB.key(fromDigest: Array(digest))
        self.authParameter = auth16
    }

    /// 临时配对阶段：用出厂回退口令（蓝牙名派生）建立会话。
    func establishPairing(auth16: [UInt8]) throws {
        try establish(password16: fallbackPassword, auth16: auth16)
    }

    /// 未认证阶段的首帧：用初始掩码异或，并附带 16 位补码校验。
    func encryptInitial(_ plain: [UInt8]) throws -> [UInt8] {
        try NinebotEncryption2.requireFrame(plain)
        var body: [UInt8] = []
        body.reserveCapacity(plain.count - 3)
        var sum = 0
        for index in 3..<plain.count {
            let value = plain[index]
            body.append(initialMask[(index - 3) & 15] ^ value)
            sum = (sum &+ Int(value)) & 0xFFFF
        }
        let complemented = (~sum) & 0xFFFF
        let trailer: [UInt8] = [0, 0, UInt8(complemented & 0xFF), UInt8((complemented >> 8) & 0xFF), 0, 0]
        return plain.slice(0, 3) + body + trailer
    }

    func decryptInitial(_ wire: [UInt8]) throws -> [UInt8] {
        guard wire.count >= 9 else { throw CryptoError.notInitialized }
        var plain = Array(wire.prefix(wire.count - 6))
        var index = 3
        while index < plain.count {
            plain[index] ^= initialMask[(index - 3) & 15]
            index += 1
        }
        return plain
    }

    func encryptFrame(counter: Int, plain: [UInt8]) throws -> [UInt8] {
        try requireSession()
        try NinebotEncryption2.requireFrame(plain)
        guard counter >= 1, counter <= 65535 else { throw CryptoError.counterOutOfRange }
        let body = try counterXor(counter: counter, body: plain.slice(3, plain.count))
        let tag = try mac(counter: counter, plain: plain)
        return plain.slice(0, 3) + body + tag + [UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)]
    }

    struct DecryptedFrame {
        let counter: Int
        let valid: Bool
        let plain: [UInt8]
    }

    func decryptFrame(_ wire: [UInt8]) throws -> DecryptedFrame {
        try requireSession()
        guard wire.count >= 9 else { throw CryptoError.badFrame }
        let counter = (Int(wire[wire.count - 2]) << 8) | Int(wire[wire.count - 1])
        let body = try counterXor(counter: counter, body: wire.slice(3, wire.count - 6))
        let plain = wire.slice(0, 3) + body
        let expected = try mac(counter: counter, plain: plain)
        var valid = true
        for index in 0..<4 where expected[index] != wire[wire.count - 6 + index] {
            valid = false
        }
        return DecryptedFrame(counter: counter, valid: valid, plain: plain)
    }

    // MARK: - 内部实现

    private func counterXor(counter: Int, body: [UInt8]) throws -> [UInt8] {
        guard let key = sessionKey else { throw CryptoError.sessionMissing }
        let nonce = makeNonce(counter: counter)
        var result = [UInt8](repeating: 0, count: body.count)
        var blockIndex = 1
        var offset = 0
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            block.replaceSubrange(1..<14, with: nonce)
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = try AESECB.encrypt(key: key, block: block)
            let count = min(16, body.count - offset)
            for index in 0..<count {
                result[offset + index] = body[offset + index] ^ mask[index]
            }
            offset += 16
            blockIndex += 1
        }
        return result
    }

    private func mac(counter: Int, plain: [UInt8]) throws -> [UInt8] {
        guard let key = sessionKey else { throw CryptoError.sessionMissing }
        let nonce = makeNonce(counter: counter)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 89
        block.replaceSubrange(1..<14, with: nonce)
        block[15] = UInt8((plain.count - 3) & 0xFF)
        var state = try AESECB.encrypt(key: key, block: block)

        let header = plain.slice(0, 3)
        var paddedHeader = [UInt8](repeating: 0, count: 16)
        paddedHeader.replaceSubrange(0..<min(3, 16), with: header[0..<min(3, 16)])
        state = try AESECB.encrypt(key: key, block: zip(state, paddedHeader).map { $0.0 ^ $0.1 })

        var offset = 3
        while offset < plain.count {
            let count = min(16, plain.count - offset)
            var bodyBlock = [UInt8](repeating: 0, count: 16)
            bodyBlock.replaceSubrange(0..<count, with: plain[offset..<(offset + count)])
            state = try AESECB.encrypt(key: key, block: zip(state, bodyBlock).map { $0.0 ^ $0.1 })
            offset += 16
        }

        block[0] = 1
        block[15] = 0
        let mask = try AESECB.encrypt(key: key, block: block)
        return (0..<4).map { state[$0] ^ mask[$0] }
    }

    private func makeNonce(counter: Int) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 13)
        nonce[2] = UInt8((counter >> 8) & 0xFF)
        nonce[3] = UInt8(counter & 0xFF)
        if let authParameter {
            nonce.replaceSubrange(4..<12, with: authParameter[0..<8])
        }
        return nonce
    }

    private func requireSession() throws {
        if sessionKey == nil || authParameter == nil { throw CryptoError.sessionMissing }
    }

    private static func requireFrame(_ frame: [UInt8]) throws {
        guard frame.count >= 3, frame[0] == NinebotFrame.header0, frame[1] == NinebotFrame.header1 else {
            throw CryptoError.badFrame
        }
    }

    private static func asciiBytes(_ value: String) -> [UInt8] {
        value.unicodeScalars.map { $0.value <= 127 ? UInt8($0.value) : UInt8(ascii: "?") }
    }
}
