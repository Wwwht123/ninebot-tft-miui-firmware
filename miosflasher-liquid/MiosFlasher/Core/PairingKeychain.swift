import Foundation
import Security

/// 配对密钥存储：Android 版把 16 字节密钥用 Keystore 里的 AES-GCM 包裹后落盘；
/// iOS 侧直接放进 Keychain（本身由 Secure Enclave 保护），按外设 UUID 区分，
/// 并且限定 ThisDeviceOnly，不会被 iCloud 钥匙串同步到别的设备。
struct PairingKeychain {
    static let service = "com.miosflasher.ios.pairing"

    @discardableResult
    static func save(_ key: [UInt8], for identifier: UUID) -> Bool {
        guard key.count == 16 else { return false }
        let account = identifier.uuidString
        let data = Data(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var insert = query
            insert.merge(attributes) { current, _ in current }
            return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func load(for identifier: UUID) -> [UInt8]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 16 else {
            return nil
        }
        return Array(data)
    }

    static func remove(for identifier: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// 删除此 App 在当前设备上保存的全部车辆配对密钥。
    /// true = 已删除；false = 原本没有；nil = Keychain 返回其他错误。
    static func removeAll() -> Bool? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        switch SecItemDelete(query as CFDictionary) {
        case errSecSuccess:
            return true
        case errSecItemNotFound:
            return false
        default:
            return nil
        }
    }
}
