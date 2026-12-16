import Foundation
import NetworkExtension

/// iOS 没有 Android 的 Wi-Fi Direct（P2P）API，所以只能「加入车机开的 SoftAP」。
/// 走 NEHotspotConfiguration 需要 Hotspot Configuration entitlement；
/// 免费开发者账号通常申请不到，因此这里保留手动加入的降级路径。
enum HotspotJoiner {
    enum JoinError: LocalizedError {
        case alreadyAssociated(String)
        case denied(String)
        case unknown(String)
        case entitlementMissing

        var errorDescription: String? {
            switch self {
            case .alreadyAssociated(let ssid): return "已连接 \(ssid)，可直接继续"
            case .denied(let reason): return "系统拒绝自动加入热点：\(reason)"
            case .unknown(let reason): return "加入热点失败：\(reason)"
            case .entitlementMissing: return "当前签名缺少 Hotspot Configuration 权限，请在系统设置里手动连接车机热点"
            }
        }
    }

    static func join(ssid: String, password: String) async throws {
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        configuration.joinOnce = false

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                guard let error = error as NSError? else {
                    continuation.resume()
                    return
                }
                if error.domain == NEHotspotConfigurationErrorDomain,
                   let code = NEHotspotConfigurationError(rawValue: error.code) {
                    switch code {
                    case .alreadyAssociated:
                        continuation.resume(throwing: JoinError.alreadyAssociated(ssid))
                    case .userDenied, .applicationIsNotInForeground:
                        continuation.resume(throwing: JoinError.denied(error.localizedDescription))
                    case .invalid, .invalidSSID, .invalidWPAPassphrase, .invalidWEPPassphrase:
                        continuation.resume(throwing: JoinError.unknown("配置参数无效（SSID 或密码不合法）"))
                    case .internalError, .unknown, .systemConfiguration:
                        continuation.resume(throwing: JoinError.entitlementMissing)
                    default:
                        continuation.resume(throwing: JoinError.unknown(error.localizedDescription))
                    }
                    return
                }
                continuation.resume(throwing: JoinError.unknown(error.localizedDescription))
            }
        }
    }

    static func leave(ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }

    /// 判断车机 TCP 端口是否可达（用于确认热点已连上、IP 正确）。
    static func probe(host: String, port: Int, timeout: TimeInterval = 3) -> Bool {
        let socket = TCPSocket()
        defer { socket.close() }
        do {
            try socket.connect(host: host, port: port, timeout: timeout)
            return true
        } catch {
            return false
        }
    }
}
