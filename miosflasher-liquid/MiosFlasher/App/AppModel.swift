import Foundation
import SwiftUI

struct LogEntry: Identifiable {
    enum Level {
        case info, success, warning, error
    }

    let id = UUID()
    let time: Date
    let text: String
    let level: Level

    var timestamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: time)
    }
}

enum BuiltinFirmware: String, CaseIterable, Identifiable {
    case mios = "mios-tft_v1.3.0.bin"
    case stock = "Stock_TFT_2.5.15_FullAB_Rollback.bin"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mios: return "mios-tft v1.3.0"
        case .stock: return "Stock 2.5.15 回滚包"
        }
    }

    var subtitle: String {
        switch self {
        case .mios: return "自定义 TFT 系统，四分区全 A/B"
        case .stock: return "官方 2.5.15 完整包，用于回滚"
        }
    }

    var expectedSize: Int {
        switch self {
        case .mios: return 4_157_087
        case .stock: return 3_995_664
        }
    }

    var resourceName: String { (rawValue as NSString).deletingPathExtension }
    var resourceExtension: String { (rawValue as NSString).pathExtension }
}

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case connecting
        case handshaking
        case awaitingPair
        case ready
        case busy(String)

        var isBusy: Bool {
            if case .busy = self { return true }
            return false
        }
    }

    // MARK: - 发布状态

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var devices: [BLEVehicleClient.Discovered] = []
    @Published private(set) var connectedName: String = ""
    @Published private(set) var serial: String = ""
    @Published private(set) var modelName: String = ""
    @Published private(set) var tftVersionText: String = "—"
    @Published private(set) var disVersionText: String = "—"
    @Published private(set) var wifi: BLEVehicleClient.WiFiInfo?
    @Published var ipText: String = ""
    @Published var portText: String = "16868"
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var statusText: String = "未连接车辆"
    @Published private(set) var flashProgress: Double = 0
    @Published private(set) var themeProgress: Double = 0
    @Published private(set) var themeBusy = false
    @Published private(set) var catalog: ThemeCatalog = .empty
    @Published private(set) var firmwareInfo: [BuiltinFirmware: String] = [:]
    @Published private(set) var targetFirmwareVersion: String = "2.5.15"

    let ble = BLEVehicleClient()

    var isConnected: Bool { !connectedName.isEmpty }

    var hotspotReady: Bool { !ipText.isEmpty }

    var canClearPairingKeys: Bool {
        guard !themeBusy else { return false }
        switch phase {
        case .idle, .awaitingPair, .ready:
            return true
        case .scanning, .connecting, .handshaking, .busy:
            return false
        }
    }

    // MARK: - 初始化

    init() {
        ble.onLog = { [weak self] text in self?.log(text, .warning) }
        ble.onStatus = { [weak self] text in self?.statusText = text }
        ble.onDiscovery = { [weak self] item in self?.upsert(device: item) }
        ble.onIdentity = { [weak self] identity in self?.handleIdentity(identity) }
        ble.onAuthenticated = { [weak self] in self?.handleAuthenticated() }
        ble.onDisconnected = { [weak self] reason in self?.handleDisconnect(reason) }
        appendLog("miosflasher for iOS 已就绪（协议对齐 Android v7.0）", .info)
    }

    // MARK: - 扫描 / 连接

    func startScan() {
        guard !phase.isBusy, !themeBusy, !isConnected else { return }
        devices.removeAll()
        phase = .scanning
        statusText = "正在扫描附近的九号车辆…"
        appendLog("开始扫描 BLE 设备", .info)
        ble.startScan()
    }

    func stopScan() {
        ble.stopScan()
        if phase == .scanning { phase = .idle }
    }

    func connect(_ device: BLEVehicleClient.Discovered) {
        guard !phase.isBusy, !themeBusy, !isConnected else { return }
        phase = .connecting
        statusText = "正在连接 \(device.name)…"
        appendLog("连接 \(device.name)（\(device.id.uuidString.prefix(8))）", .info)
        clearVehicleState()
        connectedName = device.name

        Task {
            do {
                try await ble.connect(device)
                phase = .handshaking
                statusText = "已连接，正在进行 Encryption2 握手…"
                _ = try await ble.handshake()
            } catch {
                ble.disconnect()
                phase = .idle
                statusText = error.localizedDescription
                appendLog("连接失败：\(error.localizedDescription)", .error)
                connectedName = ""
            }
        }
    }

    func disconnect() {
        ble.disconnect()
        clearVehicleState()
        connectedName = ""
        phase = .idle
        statusText = "已断开"
        appendLog("已主动断开连接", .warning)
    }

    func clearPairingKeys() {
        guard canClearPairingKeys else { return }
        if let removed = PairingKeychain.removeAll() {
            if removed {
                statusText = "本机配对密钥已清除，下次连接需重新临时配对"
                appendLog("已删除此 iPhone 保存的全部车辆配对密钥", .warning)
            } else {
                statusText = "本机没有已保存的配对密钥"
                appendLog("Keychain 中没有可清除的车辆配对密钥", .info)
            }
        } else {
            statusText = "配对密钥清除失败，请稍后重试"
            appendLog("清除本机配对密钥时 Keychain 返回错误", .error)
        }
    }

    private func upsert(device: BLEVehicleClient.Discovered) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) {
            devices[index] = device
        } else {
            devices.append(device)
        }
        devices.sort { lhs, rhs in
            if lhs.ninebotLike != rhs.ninebotLike { return lhs.ninebotLike }
            return lhs.rssi > rhs.rssi
        }
    }

    private func handleIdentity(_ identity: BLEVehicleClient.Identity) {
        serial = identity.serial
        modelName = identity.modelName ?? "未知车型"
        statusText = "已识别车辆 \(identity.serial)（\(modelName)）"
        appendLog("识别车辆 SN=\(identity.serial) 车型=\(modelName) savedKey=\(identity.savedKey)", .success)

        guard let identifier = ble.connectedIdentifier else { return }
        if identity.savedKey, let key = PairingKeychain.load(for: identifier) {
            appendLog("本机已存配对密钥，尝试自动认证…", .info)
            phase = .handshaking
            Task {
                do {
                    try await ble.login(identity, key: key)
                } catch {
                    PairingKeychain.remove(for: identifier)
                    phase = .awaitingPair
                    statusText = "旧密钥失效，请点击「临时配对」并按车把键确认"
                    appendLog("自动认证失败（\(error.localizedDescription)），已清除旧密钥", .warning)
                }
            }
        } else {
            phase = .awaitingPair
            statusText = "已识别车辆，请点击「临时配对」并按车把键确认"
        }
    }

    func pair() {
        guard phase == .awaitingPair, let identity = ble.identity else { return }
        let name = connectedName
        phase = .busy("临时配对中")
        statusText = "等待车把按键确认（最多 60 秒）…"
        appendLog("开始临时配对：\(name)，请在车把上按确认键", .info)

        Task {
            do {
                let key = try await ble.pair(identity)
                if let identifier = ble.connectedIdentifier {
                    let saved = PairingKeychain.save(key, for: identifier)
                    appendLog(
                        saved ? "配对成功，密钥已存入 Keychain" : "配对成功，但 Keychain 保存失败；下次连接需要重新配对",
                        saved ? .success : .warning
                    )
                } else {
                    appendLog("配对成功，但车辆标识已失效，密钥未保存", .warning)
                }
            } catch {
                phase = isConnected ? .awaitingPair : .idle
                statusText = error.localizedDescription
                appendLog("配对失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func handleAuthenticated() {
        appendLog("Encryption2 认证通过", .success)
        phase = .ready
        statusText = "已认证，正在读取仪表版本…"
        Task { await probeVehicle() }
    }

    private func handleDisconnect(_ reason: String) {
        appendLog("连接断开：\(reason)", .warning)
        clearVehicleState()
        connectedName = ""
        if !phase.isBusy {
            phase = .idle
            statusText = "连接已断开"
        }
    }

    private func clearVehicleState() {
        serial = ""
        modelName = ""
        tftVersionText = "—"
        disVersionText = "—"
        wifi = nil
        ipText = ""
        flashProgress = 0
        catalog = .empty
    }

    // MARK: - 版本 / Wi-Fi

    func probeVehicle() async {
        var formattedTFT: String?
        do {
            let tft = try await ble.readFirmwareVersion()
            let formatted = BLEVehicleClient.formatVersion(tft.raw)
            formattedTFT = formatted
            tftVersionText = "\(formatted)（raw=\(tft.raw), \(tft.source)）"
            appendLog("仪表版本：\(formatted) via \(tft.source)", .info)
        } catch {
            appendLog("读取仪表版本失败：\(error.localizedDescription)", .error)
        }

        do {
            let dis = try await ble.readRegister(board: BoardID.dashboard, register: 26, length: 2, timeout: 3)
            if dis.count >= 2 {
                disVersionText = BLEVehicleClient.formatVersion(dis.leU16(0))
                appendLog("中控版本：\(disVersionText)", .info)
            }
        } catch {
            appendLog("读取中控版本失败：\(error.localizedDescription)", .warning)
        }

        if let formattedTFT, formattedTFT != targetFirmwareVersion {
            appendLog("⚠️ 当前仪表版本不是 \(targetFirmwareVersion)，请勿直接刷入内置包", .warning)
        }

        do {
            wifi = try await ble.readWiFiInfo()
            if let wifi {
                ipText = wifi.ip
                portText = String(wifi.port)
                appendLog("车机 Wi-Fi：SSID=\(wifi.ssid) IP=\(wifi.ip) 端口=\(wifi.port)", .success)
                statusText = "已取得车机 Wi-Fi 信息，请加入热点 \(wifi.ssid)"
            }
        } catch {
            appendLog("读取车机 Wi-Fi 信息失败：\(error.localizedDescription)", .error)
        }
    }

    private func endpoint() -> (host: String, port: Int)? {
        let host = ipText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    // MARK: - 热点

    func joinHotspot() {
        guard !phase.isBusy, !themeBusy else { return }
        guard let wifi else {
            appendLog("尚未取得车机 Wi-Fi 信息", .warning)
            return
        }
        phase = .busy("加入热点")
        statusText = "正在加入 \(wifi.ssid)…"
        Task {
            var shouldProbe = false
            do {
                try await HotspotJoiner.join(ssid: wifi.ssid, password: wifi.password)
                appendLog("已请求系统加入热点 \(wifi.ssid)", .success)
                shouldProbe = true
            } catch let error as HotspotJoiner.JoinError {
                if case .alreadyAssociated = error {
                    appendLog("系统提示已在 \(wifi.ssid) 上", .info)
                    shouldProbe = true
                } else {
                    appendLog(error.localizedDescription, .warning)
                    statusText = "请手动到「设置 → 无线局域网」连接 \(wifi.ssid)（密码 \(wifi.password)）"
                }
            } catch {
                appendLog("加入热点失败：\(error.localizedDescription)", .error)
                statusText = "请手动到「设置 → 无线局域网」连接 \(wifi.ssid)"
            }
            phase = .ready
            if shouldProbe { probeHost() }
        }
    }

    func probeHost() {
        guard !phase.isBusy, !themeBusy else { return }
        guard let endpoint = endpoint() else {
            appendLog("车机 IP 或端口无效（端口范围 1…65535）", .warning)
            return
        }
        let host = endpoint.host
        let port = endpoint.port
        phase = .busy("探测车机")
        statusText = "正在探测 \(host):\(port)…"
        Task.detached(priority: .userInitiated) {
            let ok = HotspotJoiner.probe(host: host, port: port)
            await MainActor.run {
                if case .busy = self.phase { self.phase = .ready }
                if ok {
                    self.statusText = "车机可达，可以开始刷写"
                    self.appendLog("车机 \(host):\(port) 可达", .success)
                    self.loadThemeCatalog()
                } else {
                    self.statusText = "车机不可达，请确认已连上车机热点"
                    self.appendLog("车机 \(host):\(port) 不可达", .error)
                }
            }
        }
    }

    // MARK: - 固件刷写

    func prepareFirmwareInfo() {
        for firmware in BuiltinFirmware.allCases where firmwareInfo[firmware] == nil {
            guard let url = Bundle.main.url(forResource: firmware.resourceName, withExtension: firmware.resourceExtension),
                  let data = try? Data(contentsOf: url) else {
                firmwareInfo[firmware] = "内置文件缺失"
                continue
            }
            let bytes = [UInt8](data)
            firmwareInfo[firmware] = "\(bytes.count) B · SHA256 \(Digest.sha256Hex(bytes).prefix(16))…"
        }
    }

    func flashBuiltin(_ firmware: BuiltinFirmware) {
        guard let url = Bundle.main.url(forResource: firmware.resourceName, withExtension: firmware.resourceExtension),
              let data = try? Data(contentsOf: url) else {
            appendLog("内置固件 \(firmware.rawValue) 读取失败", .error)
            return
        }
        flash(bytes: [UInt8](data), displayName: firmware.title)
    }

    func flashCustom(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 16 * 1024 * 1024 else {
                appendLog("自定义固件过大（\(data.count) B）", .error)
                return
            }
            flash(bytes: [UInt8](data), displayName: url.lastPathComponent)
        } catch {
            appendLog("读取自定义固件失败：\(error.localizedDescription)", .error)
        }
    }

    private func flash(bytes: [UInt8], displayName: String) {
        guard !phase.isBusy, !themeBusy else {
            appendLog("请等待当前操作完成后再刷写", .warning)
            return
        }
        guard let endpoint = endpoint() else {
            appendLog("请先取得有效的车机 IP 和端口（1…65535）", .warning)
            return
        }
        let host = endpoint.host
        let port = endpoint.port
        phase = .busy("刷写中")
        flashProgress = 0
        statusText = "正在校验固件包…"
        appendLog("开始刷写：\(displayName) → \(host):\(port)", .info)

        Task.detached(priority: .userInitiated) {
            do {
                let package = try FirmwarePackage.validate(bytes)
                await MainActor.run {
                    self.appendLog("固件包校验通过：\(package.bytes.count) B / \(package.packetCount) 包", .success)
                    self.statusText = "正在与车机建立连接…"
                }
                let callbacks = WiFiOTAFlashClient.Callbacks(
                    log: { text in DispatchQueue.main.async { self.appendLog(text, .info) } },
                    progress: { value, text in
                        DispatchQueue.main.async {
                            self.flashProgress = value
                            self.statusText = text
                        }
                    }
                )
                try WiFiOTAFlashClient.flash(host: host, port: port, package: package, callbacks: callbacks)
                await MainActor.run {
                    self.phase = .ready
                    self.flashProgress = 1
                    self.statusText = "刷写完成，等待仪表重启"
                    self.appendLog("刷写完成 ✅ 仪表重启后请重新连接确认版本", .success)
                }
            } catch {
                await MainActor.run {
                    self.phase = .ready
                    self.statusText = "刷写失败：\(error.localizedDescription)"
                    self.appendLog("刷写失败：\(error.localizedDescription)", .error)
                }
            }
        }
    }

    // MARK: - 主题

    private func beginThemeOperation() -> Bool {
        guard !themeBusy, !phase.isBusy else { return false }
        themeBusy = true
        return true
    }

    private func endThemeOperation() {
        themeBusy = false
    }

    private func themeEndpoint() -> (host: String, port: Int)? {
        guard let endpoint = endpoint(), endpoint.port < 65535 else { return nil }
        return (endpoint.host, endpoint.port + 1)
    }

    /// 每次目录读取都新建 TCP 会话（对齐安卓 queryCatalog），避免复用长传后的连接。
    nonisolated private static func fetchCatalog(host: String, port: Int) throws -> ThemeCatalog {
        let client = try ThemeClient(host: host, port: port)
        defer { client.close() }
        let hello = try client.hello()
        return try client.listThemes(maxThemeBytes: hello.maxAllowed)
    }

    func loadThemeCatalog() {
        guard beginThemeOperation() else { return }
        guard let endpoint = themeEndpoint() else {
            endThemeOperation()
            appendLog("主题服务地址无效", .warning)
            return
        }
        let host = endpoint.host
        let port = endpoint.port
        Task.detached(priority: .userInitiated) {
            defer { _ = Task { @MainActor in self.endThemeOperation() } }
            var loaded: ThemeCatalog?
            var lastError: Error?
            for attempt in 1...3 {
                do {
                    loaded = try Self.fetchCatalog(host: host, port: port)
                    break
                } catch {
                    lastError = error
                    if attempt < 3 {
                        await MainActor.run {
                            self.appendLog("读取主题目录失败：\(error.localizedDescription)，正在重试 \(attempt)/2", .warning)
                        }
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                }
            }
            if let catalog = loaded {
                await MainActor.run {
                    self.catalog = catalog
                    let used = catalog.slots.filter { $0.used }.count
                    self.appendLog("主题目录：\(used)/8 槽位已用，当前显示槽位 #\(catalog.activeSlot)", .info)
                }
            } else {
                let reason = lastError?.localizedDescription ?? "未知错误"
                await MainActor.run {
                    self.appendLog("读取主题目录失败：\(reason)", .warning)
                }
            }
        }
    }

    func selectTheme(_ slot: Int) {
        guard beginThemeOperation() else { return }
        guard let endpoint = themeEndpoint() else {
            endThemeOperation()
            appendLog("主题服务地址无效", .warning)
            return
        }
        guard let info = catalog.slots.first(where: { $0.slot == slot }), info.used else {
            endThemeOperation()
            appendLog("槽位 #\(slot) 当前没有可显示的主题，请先刷新主题目录", .warning)
            return
        }
        let expectedSeq = catalog.seq
        let expectedCRC = info.crc32
        let host = endpoint.host
        let port = endpoint.port
        Task.detached(priority: .userInitiated) {
            defer { _ = Task { @MainActor in self.endThemeOperation() } }
            do {
                let client = try ThemeClient(host: host, port: port)
                let active: Int
                do {
                    active = try client.select(slot: slot, expectedCatalogSeq: expectedSeq, expectedSlotCRC32: expectedCRC)
                } catch {
                    client.close()
                    throw error
                }
                client.close()
                await MainActor.run {
                    self.appendLog("已切换主题：槽位 #\(active)", .success)
                }
                do {
                    let refreshed = try Self.fetchCatalog(host: host, port: port)
                    await MainActor.run { self.catalog = refreshed }
                } catch {
                    await MainActor.run {
                        self.appendLog("主题已切换，但刷新目录失败：\(error.localizedDescription)（可点“刷新主题目录”重试）", .warning)
                    }
                }
            } catch {
                if let refreshed = try? Self.fetchCatalog(host: host, port: port), refreshed.activeSlot == slot {
                    await MainActor.run {
                        self.catalog = refreshed
                        self.appendLog("已切换主题：槽位 #\(slot)（核对目录确认）", .success)
                    }
                } else {
                    await MainActor.run { self.appendLog("切换主题失败：\(error.localizedDescription)", .error) }
                }
            }
        }
    }

    func deleteTheme(_ slot: Int) {
        guard beginThemeOperation() else { return }
        guard let endpoint = themeEndpoint() else {
            endThemeOperation()
            appendLog("主题服务地址无效", .warning)
            return
        }
        guard let info = catalog.slots.first(where: { $0.slot == slot }), info.used else {
            endThemeOperation()
            appendLog("槽位 #\(slot) 当前没有可删除的主题，请先刷新主题目录", .warning)
            return
        }
        let expectedSeq = catalog.seq
        let expectedCRC = info.crc32
        let host = endpoint.host
        let port = endpoint.port
        Task.detached(priority: .userInitiated) {
            defer { _ = Task { @MainActor in self.endThemeOperation() } }
            do {
                let client = try ThemeClient(host: host, port: port)
                do {
                    _ = try client.delete(slot: slot, expectedCatalogSeq: expectedSeq, expectedSlotCRC32: expectedCRC)
                } catch {
                    client.close()
                    throw error
                }
                client.close()
                await MainActor.run { self.appendLog("已删除槽位 #\(slot) 的主题", .success) }
                do {
                    let refreshed = try Self.fetchCatalog(host: host, port: port)
                    await MainActor.run { self.catalog = refreshed }
                } catch {
                    await MainActor.run {
                        self.appendLog("主题已删除，但刷新目录失败：\(error.localizedDescription)（可点“刷新主题目录”重试）", .warning)
                    }
                }
            } catch {
                if let refreshed = try? Self.fetchCatalog(host: host, port: port),
                   let state = refreshed.slots.first(where: { $0.slot == slot }), !state.used {
                    await MainActor.run {
                        self.catalog = refreshed
                        self.appendLog("槽位 #\(slot) 已是空槽（核对目录确认）", .success)
                    }
                } else {
                    await MainActor.run { self.appendLog("删除主题失败：\(error.localizedDescription)", .error) }
                }
            }
        }
    }

    func uploadBundledTheme() {
        guard let url = Bundle.main.url(forResource: "eva_system01", withExtension: "ntm"),
              let data = try? Data(contentsOf: url) else {
            appendLog("内置主题文件缺失", .error)
            return
        }
        uploadTheme(bytes: [UInt8](data), activate: true)
    }

    func uploadThemeFile(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            uploadTheme(bytes: [UInt8](data), activate: true)
        } catch {
            appendLog("读取主题文件失败：\(error.localizedDescription)", .error)
        }
    }

    private func uploadTheme(bytes: [UInt8], activate: Bool) {
        guard beginThemeOperation() else { return }
        guard let endpoint = themeEndpoint() else {
            endThemeOperation()
            appendLog("请先取得有效的车机 IP 和主题服务端口", .warning)
            return
        }
        let host = endpoint.host
        let port = endpoint.port
        themeProgress = 0
        Task.detached(priority: .userInitiated) {
            defer { _ = Task { @MainActor in self.endThemeOperation() } }
            do {
                let theme = try ThemePackage.validate(bytes)
                await MainActor.run {
                    self.appendLog("主题包校验通过：\(theme.title)（\(theme.slug)）", .success)
                }
                let callbacks = (
                    log: { text in DispatchQueue.main.async { self.appendLog(text, .info) } },
                    progress: { value in DispatchQueue.main.async { self.themeProgress = value } }
                )
                let installed: Int
                do {
                    let client = try ThemeClient(host: host, port: port)
                    do {
                        installed = try client.upload(theme, activateNow: activate, log: callbacks.log, progress: callbacks.progress)
                    } catch {
                        client.close()
                        throw error
                    }
                    client.close()
                }
                await MainActor.run {
                    self.themeProgress = 1
                    self.appendLog("主题安装完成，槽位 #\(installed)", .success)
                }
                do {
                    // 上传结束后用全新的 TCP 会话刷新目录，不复用长传连接。
                    let catalog = try Self.fetchCatalog(host: host, port: port)
                    await MainActor.run { self.catalog = catalog }
                } catch {
                    await MainActor.run {
                        self.appendLog("主题已安装，但刷新目录失败：\(error.localizedDescription)（可点“刷新主题目录”重试）", .warning)
                    }
                }
            } catch {
                await MainActor.run {
                    self.themeProgress = 0
                    self.appendLog("上传主题失败：\(error.localizedDescription)", .error)
                }
            }
        }
    }

    // MARK: - 日志

    func appendLog(_ text: String, _ level: LogEntry.Level) {
        logs.append(LogEntry(time: Date(), text: text, level: level))
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }

    private func log(_ text: String, _ level: LogEntry.Level) {
        appendLog(text, level)
    }
}
