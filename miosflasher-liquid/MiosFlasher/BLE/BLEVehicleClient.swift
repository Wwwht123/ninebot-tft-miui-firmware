import Foundation
import CoreBluetooth

enum BLEError: LocalizedError {
    case bluetoothUnavailable(String)
    case nameMissing
    case serviceMissing
    case characteristicMissing
    case notConnected
    case timeout(String)
    case disconnected(String)
    case rejected(String)
    case notAuthenticated
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let state): return "蓝牙不可用（\(state)）"
        case .nameMissing: return "蓝牙广播名称为空，无法派生 Encryption2 初始密钥"
        case .serviceMissing: return "未找到 Ninebot 私有服务（6e400001）"
        case .characteristicMissing: return "未找到可写/可通知的 BLE 特征值"
        case .notConnected: return "车辆未连接"
        case .timeout(let label): return "\(label) 超时"
        case .disconnected(let reason): return "连接已断开：\(reason)"
        case .rejected(let label): return "\(label) 被车机拒绝"
        case .notAuthenticated: return "尚未通过 Encryption2 认证"
        case .badResponse(let label): return "\(label) 返回值异常"
        }
    }
}

/// 通过 BLE 与九号车机通信：连接、Encryption2 握手/配对、寄存器读写。
/// 所有 CBCentralManager / CBPeripheral 回调都跑在主队列，因此内部状态不需要额外加锁。
final class BLEVehicleClient: NSObject {
    struct Discovered {
        let id: UUID
        let name: String
        let rssi: Int
        let ninebotLike: Bool
        let peripheral: CBPeripheral
    }

    struct Identity {
        let savedKey: Bool
        let authParameter: [UInt8]
        let serialBytes: [UInt8]
        let serial: String

        var modelName: String? { VehicleModelCatalog.displayName(serial: serial) }
    }

    struct WiFiInfo {
        let ssid: String
        let password: String
        let ip: String
        let port: Int
    }

    static let nordicService = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dcca9e")
    static let nordicTX = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    static let nordicRX = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")
    static let ninebotService = CBUUID(string: "6e400001-0000-0000-006e-696e65626f74")
    static let ninebotTX = CBUUID(string: "6e400002-0000-0000-006e-696e65626f74")
    static let ninebotRX = CBUUID(string: "6e400003-0000-0000-006e-696e65626f74")

    // MARK: - 对外回调

    var onLog: ((String) -> Void)?
    var onDiscovery: ((Discovered) -> Void)?
    var onStatus: ((String) -> Void)?
    var onIdentity: ((Identity) -> Void)?
    var onAuthenticated: (() -> Void)?
    var onDisconnected: ((String) -> Void)?

    // MARK: - 状态

    private(set) var identity: Identity?
    private(set) var isAuthenticated = false
    private(set) var connectedIdentifier: UUID?
    private(set) var connectedName: String = ""

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var txCharacteristic: CBCharacteristic?
    private var rxCharacteristic: CBCharacteristic?
    private var crypto: NinebotEncryption2?
    private var deviceName = ""
    private var counter = 2
    private var highestReceived = -1
    private var rxBuffer: [UInt8] = []
    private var pending: Pending?

    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var servicesContinuation: CheckedContinuation<Void, Error>?
    private var characteristicsContinuation: CheckedContinuation<Void, Error>?
    private var characteristicsService: CBService?
    private var notifyContinuation: CheckedContinuation<Void, Error>?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    // 每次等待都有独立编号，旧连接的超时计时器不能终止新的连接流程。
    private var connectGeneration = 0
    private var servicesGeneration = 0
    private var characteristicsGeneration = 0
    private var notifyGeneration = 0
    private var writeGeneration = 0

    private final class Pending {
        let label: String
        let initial: Bool
        let predicate: ([UInt8]) -> Bool
        let interim: (([UInt8]) -> Void)?
        let failOnInvalidMAC: Bool
        var continuation: CheckedContinuation<[UInt8], Error>?
        var timeoutItem: DispatchWorkItem?
        var finished = false

        init(
            label: String,
            initial: Bool,
            failOnInvalidMAC: Bool = false,
            interim: (([UInt8]) -> Void)? = nil,
            predicate: @escaping ([UInt8]) -> Bool
        ) {
            self.label = label
            self.initial = initial
            self.failOnInvalidMAC = failOnInvalidMAC
            self.interim = interim
            self.predicate = predicate
        }
    }

    // MARK: - 扫描 / 连接

    func startScan() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        } else if central?.state == .poweredOn {
            central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    func stopScan() {
        central?.stopScan()
    }

    func connect(_ target: Discovered) async throws {
        guard let central else { throw BLEError.bluetoothUnavailable("未初始化") }
        guard central.state == .poweredOn else { throw BLEError.bluetoothUnavailable("state=\(central.state.rawValue)") }
        stopScan()

        deviceName = target.name
        connectedName = target.name
        connectedIdentifier = target.id
        identity = nil
        isAuthenticated = false
        counter = 2
        highestReceived = -1
        rxBuffer.removeAll()
        crypto = nil
        txCharacteristic = nil
        rxCharacteristic = nil

        let peripheral = target.peripheral
        self.peripheral = peripheral
        peripheral.delegate = self

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connectGeneration += 1
            let generation = connectGeneration
            connectContinuation = continuation
            central.connect(peripheral, options: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.connectGeneration == generation, let cont = self.connectContinuation else { return }
                self.connectContinuation = nil
                central.cancelPeripheralConnection(peripheral)
                cont.resume(throwing: BLEError.timeout("BLE 连接"))
            }
        }
        onStatus?("已连接 \(target.name)，正在发现服务…")
        try await discoverServices()
        try await discoverCharacteristics()
        try await enableNotifications()
    }

    func disconnect() {
        guard let central, let peripheral else { return }
        central.cancelPeripheralConnection(peripheral)
    }

    private func discoverServices() async throws {
        guard let peripheral else { throw BLEError.notConnected }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            servicesGeneration += 1
            let generation = servicesGeneration
            servicesContinuation = continuation
            peripheral.discoverServices([BLEVehicleClient.nordicService, BLEVehicleClient.ninebotService])
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.servicesGeneration == generation, let cont = self.servicesContinuation else { return }
                self.servicesContinuation = nil
                cont.resume(throwing: BLEError.timeout("发现服务"))
            }
        }
    }

    private func discoverCharacteristics() async throws {
        guard let peripheral else { throw BLEError.notConnected }
        let services = (peripheral.services ?? []).filter {
            $0.uuid == BLEVehicleClient.nordicService || $0.uuid == BLEVehicleClient.ninebotService
        }
        guard !services.isEmpty else { throw BLEError.serviceMissing }

        var lastError: Error = BLEError.characteristicMissing
        for service in services {
            txCharacteristic = nil
            rxCharacteristic = nil
            do {
                try await discoverCharacteristics(for: service)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func discoverCharacteristics(for service: CBService) async throws {
        guard let peripheral else { throw BLEError.notConnected }
        let isNordic = service.uuid == BLEVehicleClient.nordicService
        let tx = isNordic ? BLEVehicleClient.nordicTX : BLEVehicleClient.ninebotTX
        let rx = isNordic ? BLEVehicleClient.nordicRX : BLEVehicleClient.ninebotRX
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            characteristicsGeneration += 1
            let generation = characteristicsGeneration
            characteristicsContinuation = continuation
            characteristicsService = service
            peripheral.discoverCharacteristics([tx, rx], for: service)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.characteristicsGeneration == generation, let cont = self.characteristicsContinuation else { return }
                self.characteristicsContinuation = nil
                self.characteristicsService = nil
                cont.resume(throwing: BLEError.timeout("发现特征值"))
            }
        }
    }

    private func enableNotifications() async throws {
        guard let peripheral, let rx = rxCharacteristic else { throw BLEError.characteristicMissing }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            notifyGeneration += 1
            let generation = notifyGeneration
            notifyContinuation = continuation
            peripheral.setNotifyValue(true, for: rx)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.notifyGeneration == generation, let cont = self.notifyContinuation else { return }
                self.notifyContinuation = nil
                cont.resume(throwing: BLEError.timeout("开启通知"))
            }
        }
    }

    // MARK: - 握手 / 配对 / 认证

    /// 上电后第一步：用初始掩码发 precomm，拿到 savedKey / auth / SN。
    func handshake() async throws -> Identity {
        guard !deviceName.isEmpty else { throw BLEError.nameMissing }
        let encryption = try NinebotEncryption2(bluetoothName: deviceName)
        crypto = encryption

        let plain = Hex.bytes("5AA5003E045B00")
        let wire = try encryption.encryptInitial(plain)
        let response = try await awaitFrame(label: "Encryption2 握手", initial: true, wire: wire, timeout: 10) {
            $0.count >= 37 && $0[3] == 4 && $0[5] == 91
        }
        // awaitFrame 在 initial 模式下已经用 decryptInitial 解出明文，这里不能再解一次。
        let decrypted = response
        guard decrypted.count >= 37 else { throw BLEError.badResponse("握手缺少 14 字节 SN") }

        func normalizedSerial(_ bytes: [UInt8]) -> String {
            String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
        }
        func isValidSerial(_ value: String) -> Bool {
            value.count == 14 && value.unicodeScalars.allSatisfy {
                (48...57).contains($0.value) || (65...90).contains($0.value)
            }
        }

        let responseSerial = normalizedSerial(decrypted.slice(23, 37))
        let advertisedSerial = normalizedSerial(Array(deviceName.utf8))
        let serial: String
        let serialBytes: [UInt8]
        if isValidSerial(responseSerial) {
            serial = responseSerial
            serialBytes = Array(responseSerial.utf8)
            onLog?("车辆 SN 来源：握手帧")
        } else if isValidSerial(advertisedSerial) {
            serial = advertisedSerial
            serialBytes = Array(advertisedSerial.utf8)
            onLog?("握手 SN 无效，已使用蓝牙广播名中的 14 位 SN")
        } else {
            throw BLEError.badResponse("车辆未返回有效的 14 字节 SN")
        }

        let identity = Identity(
            savedKey: decrypted[6] != 0,
            authParameter: decrypted.slice(7, 23),
            serialBytes: serialBytes,
            serial: serial
        )
        self.identity = identity
        onIdentity?(identity)
        return identity
    }

    /// 用已保存（或刚配对得到）的密钥走 login。
    func login(_ identity: Identity, key: [UInt8]) async throws {
        guard let crypto else { throw BLEError.notAuthenticated }
        guard key.count == 16 else { throw CryptoError.badLength("配对密钥") }
        try crypto.establish(password16: key, auth16: identity.authParameter)
        counter = 2
        highestReceived = -1
        try await authenticate(serialBytes: identity.serialBytes, failOnInvalidMAC: true)
        isAuthenticated = true
        onAuthenticated?()
    }

    /// 临时配对：需要用户在车把上按确认键。
    func pair(_ identity: Identity) async throws -> [UInt8] {
        guard let crypto else { throw BLEError.notAuthenticated }
        guard identity.serialBytes.count == 14 else { throw BLEError.badResponse("配对所需的 14 字节 SN") }
        var secret = [UInt8](repeating: 0, count: 32)
        for index in 0..<32 { secret[index] = UInt8.random(in: 0...255) }

        try crypto.establish(password16: Array(secret[0..<16]), auth16: identity.authParameter)
        counter = 2
        highestReceived = -1

        let authFrame = Hex.bytes("5AA50E3E045D00") + identity.serialBytes
        for _ in 0..<3 {
            try await sendEncryptedNoWait(authFrame)
            // 与 Android 完全一致：每帧间隔 510ms，第三帧发送后同样等待 510ms 再发配对请求。
            try await Task.sleep(nanoseconds: 510_000_000)
        }
        onStatus?("已发送配对认证帧，请按车把上的确认键…")

        try crypto.establishPairing(auth16: identity.authParameter)
        highestReceived = -1
        let pairFrame = Hex.bytes("5AA5203E045C00") + secret
        let response = try await request(pairFrame, label: "配对确认", timeout: 60, interim: { [weak self] frame in
            if frame.count >= 7, frame[3] == 4, frame[5] == 92, frame[6] == 0 {
                self?.onStatus?("车机已收到配对请求，请在 60 秒内短按车把确认键…")
            }
        }) {
            $0.count >= 7 && $0[3] == 4 && $0[5] == 92 && $0[6] != 0
        }
        guard response[6] == 1 else { throw BLEError.rejected("临时配对") }

        let key = Array(secret[0..<16])
        try crypto.establish(password16: key, auth16: identity.authParameter)
        highestReceived = -1
        try await authenticate(serialBytes: identity.serialBytes, failOnInvalidMAC: false)
        isAuthenticated = true
        onAuthenticated?()
        return key
    }

    private func authenticate(serialBytes: [UInt8], failOnInvalidMAC: Bool) async throws {
        let frame = Hex.bytes("5AA50E3E045D00") + serialBytes
        let response = try await request(
            frame,
            label: "Encryption2 认证",
            timeout: failOnInvalidMAC ? 3.5 : 6,
            failOnInvalidMAC: failOnInvalidMAC
        ) {
            $0.count >= 7 && $0[3] == 4 && $0[5] == 93
        }
        guard response[6] == 1 else { throw BLEError.rejected("Encryption2 认证") }
    }

    // MARK: - 寄存器读写

    func readRegister(board: UInt8, register: UInt8, length: Int, timeout: TimeInterval = 6) async throws -> [UInt8] {
        guard isAuthenticated else { throw BLEError.notAuthenticated }
        guard length >= 0, length <= 255 else { throw BLEError.badResponse("寄存器读取长度 \(length)") }
        let plain = NinebotFrame(
            src: NinebotCMD.appSource,
            dst: board,
            cmd: NinebotCMD.read,
            index: register,
            payload: [UInt8(length)]
        ).encoded
        let label = "读取 0x\(String(format: "%02X", board))/0x\(String(format: "%02X", register))"
        let response = try await request(plain, label: label, timeout: timeout) { frame in
            frame.count >= 7 + length
                && frame[3] == board
                && frame[4] == NinebotCMD.appSource
                && frame[5] == NinebotCMD.readResponse
                && frame[6] == register
        }
        return response.slice(7, 7 + length)
    }

    func writeRegisterNoResponse(board: UInt8, register: UInt8, payload: [UInt8]) async throws {
        guard isAuthenticated else { throw BLEError.notAuthenticated }
        let plain = NinebotFrame(
            src: NinebotCMD.appSource,
            dst: board,
            cmd: NinebotCMD.writeNoResponse,
            index: register,
            payload: payload
        ).encoded
        try await sendEncryptedNoWait(plain)
    }

    /// 与 Android 版一致：先读 TFT 0x23/0x01；失败或返回 0 时回落到 TFT 0x23/0x1A。
    func readFirmwareVersion() async throws -> (raw: Int, source: String) {
        do {
            let tft = try await readRegister(board: BoardID.tft, register: 1, length: 2, timeout: 3.5)
            let tftRaw = tft.leU16(0)
            if tftRaw != 0 { return (tftRaw, "TFT 0x23/0x01") }
        } catch {
            onLog?("TFT 0x01 读取失败，回退读取 TFT 0x1A：\(error.localizedDescription)")
        }
        let fallback = try await readRegister(board: BoardID.tft, register: 26, length: 2, timeout: 3)
        return (fallback.leU16(0), "TFT 0x23/0x1A")
    }

    static func formatVersion(_ raw: Int) -> String {
        let major = (raw >> 8) & 15
        let minor = (raw >> 4) & 15
        let patch = raw & 15
        return "\(major).\(minor).\(patch)"
    }

    /// 从车机读 Wi-Fi 直连信息。仅 SSID 是必需项，其余字段与安卓一样提供安全默认值。
    func readWiFiInfo() async throws -> WiFiInfo {
        let ssidBytes = try await readRegister(board: BoardID.tft, register: 227, length: 16, timeout: 3.5)
        let passwordBytes = try? await readRegister(board: BoardID.tft, register: 235, length: 8, timeout: 2.5)
        let ipBytes = try? await readRegister(board: BoardID.tft, register: 239, length: 4, timeout: 3)
        let portBytes = try? await readRegister(board: BoardID.tft, register: 243, length: 4, timeout: 2.5)

        let ssid = (ssidBytes.nullTerminatedString(from: 0, to: 16) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { throw BLEError.badResponse("Wi-Fi SSID 读取") }
        let password = (passwordBytes?.nullTerminatedString(from: 0, to: passwordBytes?.count ?? 0) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var ip = "192.168.1.1"
        if let ipBytes, let parsed = Self.parseIPv4Flexible(ipBytes), parsed != "0.0.0.0" {
            ip = parsed
        }
        var port = 16868
        if let portBytes {
            if portBytes.count >= 4 {
                let value = Int(portBytes.leI32(0))
                if value > 0, value <= 65535 { port = value }
            } else if portBytes.count >= 2 {
                let value = portBytes.leU16(0)
                if value > 0, value <= 65535 { port = value }
            }
        }
        return WiFiInfo(ssid: ssid, password: password, ip: ip, port: port)
    }

    private static func parseIPv4Flexible(_ bytes: [UInt8]) -> String? {
        guard bytes.count >= 4 else { return nil }
        let b = Array(bytes.prefix(4)).map(Int.init)
        if b.allSatisfy({ $0 == 0 }) { return "0.0.0.0" }
        let forwardPrivate = (b[0] == 192 && b[1] == 168) || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
        let reversePrivate = (b[3] == 192 && b[2] == 168) || b[3] == 10 || (b[3] == 172 && (16...31).contains(b[2]))
        let ordered = (!forwardPrivate && reversePrivate) ? Array(b.reversed()) : b
        return ordered.map(String.init).joined(separator: ".")
    }

    // MARK: - 收发

    private func encryptWire(_ plain: [UInt8]) throws -> [UInt8] {
        guard let crypto else { throw BLEError.notAuthenticated }
        let requestCounter = counter
        counter += 1
        guard requestCounter >= 1, requestCounter <= 65535 else { throw BLEError.badResponse("Encryption2 计数器越界") }
        return try crypto.encryptFrame(counter: requestCounter, plain: plain)
    }

    private func sendEncryptedNoWait(_ plain: [UInt8]) async throws {
        let wire = try encryptWire(plain)
        try await write(wire: wire)
    }

    /// 发送指定明文帧并等待匹配响应。
    private func request(
        _ plain: [UInt8],
        label: String,
        timeout: TimeInterval,
        failOnInvalidMAC: Bool = false,
        interim: (([UInt8]) -> Void)? = nil,
        predicate: @escaping ([UInt8]) -> Bool
    ) async throws -> [UInt8] {
        let wire = try encryptWire(plain)
        return try await awaitFrame(
            label: label,
            initial: false,
            wire: wire,
            timeout: timeout,
            failOnInvalidMAC: failOnInvalidMAC,
            interim: interim,
            predicate: predicate
        )
    }

    private func awaitFrame(
        label: String,
        initial: Bool,
        wire: [UInt8],
        timeout: TimeInterval,
        failOnInvalidMAC: Bool = false,
        interim: (([UInt8]) -> Void)? = nil,
        predicate: @escaping ([UInt8]) -> Bool
    ) async throws -> [UInt8] {
        if let current = pending, !current.finished {
            throw BLEError.rejected("上一条 \(current.label) 尚未完成")
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], Error>) in
            let ticket = Pending(
                label: label,
                initial: initial,
                failOnInvalidMAC: failOnInvalidMAC,
                interim: interim,
                predicate: predicate
            )
            ticket.continuation = continuation
            self.pending = ticket

            let item = DispatchWorkItem { [weak self] in
                guard let self, let current = self.pending, current === ticket, !ticket.finished else { return }
                ticket.finished = true
                self.pending = nil
                ticket.continuation?.resume(throwing: BLEError.timeout(label))
                ticket.continuation = nil
            }
            ticket.timeoutItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)

            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.write(wire: wire)
                } catch {
                    self.fail(ticket, error)
                }
            }
        }
    }

    private func fail(_ ticket: Pending, _ error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.pending, current === ticket, !ticket.finished else { return }
            ticket.finished = true
            self.pending = nil
            ticket.timeoutItem?.cancel()
            ticket.continuation?.resume(throwing: error)
            ticket.continuation = nil
        }
    }

    private func write(wire: [UInt8]) async throws {
        guard let peripheral, let tx = txCharacteristic else { throw BLEError.characteristicMissing }
        // 优先使用带 GATT 应答的写入，逐包等待外设确认，避免无应答队列丢包或写得太快。
        let useResponse = tx.properties.contains(.write)
        let preference: CBCharacteristicWriteType = useResponse ? .withResponse : .withoutResponse
        let chunkSize = max(20, peripheral.maximumWriteValueLength(for: preference))
        var offset = 0
        while offset < wire.count {
            let end = min(offset + chunkSize, wire.count)
            let packet = Data(wire[offset..<end])
            if useResponse {
                try await writeWithResponse(packet, to: tx, peripheral: peripheral)
            } else {
                peripheral.writeValue(packet, for: tx, type: .withoutResponse)
                if end < wire.count { try await Task.sleep(nanoseconds: 12_000_000) }
            }
            offset = end
        }
    }

    private func writeWithResponse(_ data: Data, to characteristic: CBCharacteristic, peripheral: CBPeripheral) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeGeneration += 1
            let generation = writeGeneration
            writeContinuation = continuation
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.writeGeneration == generation, let cont = self.writeContinuation else { return }
                self.writeContinuation = nil
                cont.resume(throwing: BLEError.timeout("BLE 写入"))
            }
        }
    }

    // MARK: - 通知解析

    private func ingest(_ data: [UInt8]) {
        rxBuffer.append(contentsOf: data)
        while rxBuffer.count >= 3 {
            if rxBuffer[0] != NinebotFrame.header0 || rxBuffer[1] != NinebotFrame.header1 {
                if let index = rxBuffer.firstIndex(of: NinebotFrame.header0) {
                    rxBuffer.removeFirst(index)
                } else {
                    rxBuffer.removeAll()
                    return
                }
                continue
            }
            let payloadLength = Int(rxBuffer[2])
            let total = payloadLength + 13
            guard rxBuffer.count >= total else { return }
            let wire = rxBuffer.slice(0, total)
            rxBuffer.removeFirst(total)
            handle(wire: wire)
        }
    }

    private func handle(wire: [UInt8]) {
        guard let ticket = pending, !ticket.finished else { return }
        let plain: [UInt8]
        if ticket.initial {
            guard let crypto, let decoded = try? crypto.decryptInitial(wire) else { return }
            plain = decoded
        } else {
            guard let crypto, let decoded = try? crypto.decryptFrame(wire) else { return }
            if !decoded.valid {
                if ticket.failOnInvalidMAC {
                    fail(ticket, BLEError.rejected("本机已存密钥认证（MAC 不匹配，可能已过期）"))
                } else {
                    onLog?("收到 MAC 校验失败的帧（counter=\(decoded.counter)），已丢弃")
                }
                return
            }
            if decoded.counter <= highestReceived { return }
            highestReceived = decoded.counter
            counter = max(counter, decoded.counter + 1)
            plain = decoded.plain
        }
        guard plain.count >= 7, plain.count == Int(plain[2]) + 7 else {
            onLog?("收到长度不一致的明文帧，已丢弃")
            return
        }
        if ticket.predicate(plain) {
            ticket.finished = true
            ticket.timeoutItem?.cancel()
            pending = nil
            ticket.continuation?.resume(returning: plain)
            ticket.continuation = nil
        } else {
            ticket.interim?(plain)
        }
    }
}

// MARK: - CBCentralManagerDelegate / CBPeripheralDelegate

extension BLEVehicleClient: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            onStatus?("蓝牙已就绪，开始扫描…")
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        case .unauthorized:
            onStatus?("蓝牙权限被拒绝，请在系统设置中允许")
        case .poweredOff:
            onStatus?("请打开蓝牙")
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advertised?.isEmpty == false ? advertised : peripheral.name) ?? ""
        guard !name.isEmpty else { return }
        let item = Discovered(
            id: peripheral.identifier,
            name: name,
            rssi: RSSI.intValue,
            ninebotLike: VehicleModelCatalog.looksLikeNinebotName(name),
            peripheral: peripheral
        )
        onDiscovery?(item)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        connectGeneration += 1
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        connectGeneration += 1
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume(throwing: BLEError.disconnected(error?.localizedDescription ?? "连接失败"))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        connectGeneration += 1
        servicesGeneration += 1
        characteristicsGeneration += 1
        notifyGeneration += 1
        writeGeneration += 1
        let reason = error?.localizedDescription ?? "已断开"
        isAuthenticated = false
        if let cont = writeContinuation {
            writeContinuation = nil
            cont.resume(throwing: BLEError.disconnected(reason))
        }
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume(throwing: BLEError.disconnected(reason))
        }
        if let cont = servicesContinuation {
            servicesContinuation = nil
            cont.resume(throwing: BLEError.disconnected(reason))
        }
        if let cont = characteristicsContinuation {
            characteristicsContinuation = nil
            characteristicsService = nil
            cont.resume(throwing: BLEError.disconnected(reason))
        }
        if let cont = notifyContinuation {
            notifyContinuation = nil
            cont.resume(throwing: BLEError.disconnected(reason))
        }
        if let ticket = pending, !ticket.finished {
            ticket.finished = true
            pending = nil
            ticket.timeoutItem?.cancel()
            ticket.continuation?.resume(throwing: BLEError.disconnected(reason))
            ticket.continuation = nil
        }
        onDisconnected?(reason)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral, let cont = servicesContinuation else { return }
        servicesGeneration += 1
        servicesContinuation = nil
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral, service === characteristicsService, let cont = characteristicsContinuation else { return }
        characteristicsGeneration += 1
        characteristicsContinuation = nil
        characteristicsService = nil
        if let error {
            cont.resume(throwing: error)
            return
        }
        for characteristic in service.characteristics ?? [] {
            let isTX = characteristic.uuid == BLEVehicleClient.nordicTX || characteristic.uuid == BLEVehicleClient.ninebotTX
            let isRX = characteristic.uuid == BLEVehicleClient.nordicRX || characteristic.uuid == BLEVehicleClient.ninebotRX
            if isTX, characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) {
                txCharacteristic = characteristic
            }
            if isRX, characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                rxCharacteristic = characteristic
            }
        }
        if txCharacteristic == nil || rxCharacteristic == nil {
            cont.resume(throwing: BLEError.characteristicMissing)
        } else {
            cont.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, let cont = notifyContinuation else { return }
        notifyGeneration += 1
        notifyContinuation = nil
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, let cont = writeContinuation else { return }
        writeGeneration += 1
        writeContinuation = nil
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, error == nil, let data = characteristic.value else { return }
        ingest([UInt8](data))
    }
}
