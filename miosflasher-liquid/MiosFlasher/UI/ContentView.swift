import SwiftUI
import UniformTypeIdentifiers

private struct PendingFlash: Identifiable {
    let id = UUID()
    let displayName: String
    let action: () -> Void
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var importingFirmware = false
    @State private var importingTheme = false
    @State private var confirmingKeyReset = false
    @State private var pendingFlash: PendingFlash?
    @State private var slotPendingDeletion: ThemeSlot?

    var body: some View {
        ZStack {
            LiquidBackground()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 17) {
                    header
                    statusBar
                    connectSection
                    hotspotSection
                    flashSection
                    themeSection
                    logSection
                    footnote
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 30)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.prepareFirmwareInfo() }
        .fileImporter(isPresented: $importingFirmware, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                pendingFlash = PendingFlash(displayName: url.lastPathComponent) {
                    model.flashCustom(url: url)
                }
            }
        }
        .fileImporter(isPresented: $importingTheme, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.uploadThemeFile(url: url)
            }
        }
        .confirmationDialog("清除本机配对密钥？", isPresented: $confirmingKeyReset, titleVisibility: .visible) {
            Button("清除全部本机密钥", role: .destructive) {
                model.clearPairingKeys()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("只删除此 iPhone 保存的车辆配对密钥，不影响车机。下次连接需要重新临时配对。")
        }
        .confirmationDialog("确认刷写固件？", isPresented: Binding(
            get: { pendingFlash != nil },
            set: { if !$0 { pendingFlash = nil } }
        ), titleVisibility: .visible) {
            if let pendingFlash {
                Button("确认刷入 \(pendingFlash.displayName)", role: .destructive) {
                    self.pendingFlash = nil
                    pendingFlash.action()
                }
            }
            Button("取消", role: .cancel) { pendingFlash = nil }
        } message: {
            VStack(alignment: .leading, spacing: 6) {
                Text("车辆必须静止、车速为 0，保持通电和手机亮屏；传输完成后仍需等待四个分区写完。")
                if !model.tftVersionText.hasPrefix("2.5.15") {
                    Text("当前未确认 TFT 2.5.15，强刷不匹配版本可能导致仪表无法启动。")
                }
            }
        }
        .confirmationDialog("删除这个主题？", isPresented: Binding(
            get: { slotPendingDeletion != nil },
            set: { if !$0 { slotPendingDeletion = nil } }
        ), titleVisibility: .visible) {
            if let slot = slotPendingDeletion {
                Button("删除槽位 #\(slot.slot)", role: .destructive) {
                    model.deleteTheme(slot.slot)
                    slotPendingDeletion = nil
                }
            }
            Button("取消", role: .cancel) { slotPendingDeletion = nil }
        } message: {
            Text("删除只影响该主题槽位，操作前请确认不再需要它。")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Palette.blue.opacity(0.52), Palette.violet.opacity(0.20)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.32), lineWidth: 1)
                    )
                Image(systemName: "speedometer")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundColor(.white)
            }
            .frame(width: 58, height: 58)
            .shadow(color: Palette.blue.opacity(0.25), radius: 18, x: 0, y: 8)

            VStack(alignment: .leading, spacing: 5) {
                Text("miosflasher")
                    .font(.system(size: 29, weight: .heavy, design: .rounded))
                    .foregroundColor(Palette.text)
                Text("九号仪表 TFT · iOS 移植版 7.0")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.muted)
                HStack(spacing: 6) {
                    Label("Liquid Glass", systemImage: "sparkles")
                    Text("·")
                    Text("mios-tft v1.3.0")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Palette.blue)
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 2)
    }

    private var statusBar: some View {
        StatusBadge(text: model.statusText, color: statusColor)
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle: return Palette.muted
        case .scanning, .connecting, .handshaking: return Palette.blue
        case .awaitingPair: return Palette.amber
        case .ready: return Palette.green
        case .busy: return Palette.amber
        }
    }

    // MARK: - 第 1 步：连接 + 认证

    private var connectSection: some View {
        Card("1 · 连接车辆", subtitle: "BLE 握手 → Encryption2 认证，成功后自动读取仪表版本") {
            HStack(spacing: 10) {
                ActionButton(title: "扫描车辆", tint: Palette.blue, enabled: !model.phase.isBusy && !model.isConnected && !model.themeBusy) {
                    model.startScan()
                }
                ActionButton(title: "临时配对", tint: Palette.amber, filled: true, enabled: model.phase == .awaitingPair) {
                    model.pair()
                }
            }

            ActionButton(title: "清除本机配对密钥", tint: Palette.red, filled: false, enabled: model.canClearPairingKeys) {
                confirmingKeyReset = true
            }
            Text("只删除此 iPhone 保存的全部车辆配对密钥，不影响车机；下次连接需重新临时配对。")
                .font(.system(size: 10))
                .foregroundColor(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)

            if !model.devices.isEmpty {
                VStack(spacing: 9) {
                    ForEach(model.devices, id: \.id) { device in
                        Button {
                            model.connect(device)
                        } label: {
                            HStack(spacing: 11) {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.system(size: 16))
                                    .foregroundColor(device.ninebotLike ? Palette.blue : Palette.muted)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(device.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(device.ninebotLike ? Palette.text : Palette.muted)
                                    Text(device.ninebotLike ? "疑似九号车辆" : "未知设备")
                                        .font(.system(size: 10))
                                        .foregroundColor(Palette.muted)
                                }
                                Spacer()
                                Text("\(device.rssi) dBm")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(Palette.muted)
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 11)
                            .background(GlassField(cornerRadius: 15))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.phase.isBusy || model.isConnected || model.themeBusy)
                    }
                }
            }

            if model.isConnected {
                VStack(alignment: .leading, spacing: 7) {
                    KeyValueRow(key: "设备", value: model.connectedName)
                    KeyValueRow(key: "SN", value: model.serial)
                    KeyValueRow(key: "车型", value: model.modelName)
                    KeyValueRow(key: "仪表", value: model.tftVersionText)
                    KeyValueRow(key: "中控", value: model.disVersionText)
                }
                .padding(12)
                .background(GlassField(cornerRadius: 15))

                ActionButton(title: "断开连接", tint: Palette.altButton, filled: false) {
                    model.disconnect()
                }
            }
        }
    }

    // MARK: - 第 2 步：热点

    private var hotspotSection: some View {
        Card("2 · 建立 Wi-Fi 通道", subtitle: "iOS 没有 Wi-Fi Direct，改为加入车机热点（TCP 16868/16869）") {
            if let wifi = model.wifi {
                VStack(spacing: 7) {
                    KeyValueRow(key: "SSID", value: wifi.ssid)
                    KeyValueRow(key: "密码", value: wifi.password)
                }
                .padding(12)
                .background(GlassField(cornerRadius: 15))
            }
            HStack(spacing: 10) {
                TextField("车机 IP", text: Binding(
                    get: { model.ipText },
                    set: { model.ipText = $0 }
                ))
                .textFieldStyle(.plain)
                .keyboardType(.decimalPad)
                .font(.system(size: 13, design: .monospaced))
                .padding(12)
                .background(GlassField(cornerRadius: 14))
                .foregroundColor(Palette.text)

                TextField("端口", text: Binding(
                    get: { model.portText },
                    set: { model.portText = $0 }
                ))
                .textFieldStyle(.plain)
                .keyboardType(.numberPad)
                .font(.system(size: 13, design: .monospaced))
                .frame(width: 78)
                .padding(12)
                .background(GlassField(cornerRadius: 14))
                .foregroundColor(Palette.text)
            }

            HStack(spacing: 10) {
                ActionButton(title: "加入热点", tint: Palette.blue, enabled: model.wifi != nil && !model.phase.isBusy && !model.themeBusy) {
                    model.joinHotspot()
                }
                ActionButton(title: "探测车机", tint: Palette.green, enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy) {
                    model.probeHost()
                }
            }
            Text("免签名版本通常没有 Hotspot Configuration 权限：到「设置 → 无线局域网」手动连接上面这个 SSID 即可，密码同上。")
                .font(.system(size: 11))
                .foregroundColor(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 第 3 步：刷写

    private var flashSection: some View {
        Card("3 · 刷写固件", subtitle: "D2X5 校验通过后才会写入，失败可回滚") {
            KeyValueRow(key: "目标", value: model.targetFirmwareVersion + "（TFT 0x23）")
            ForEach(BuiltinFirmware.allCases) { firmware in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(firmware.title)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundColor(Palette.text)
                            Text(firmware.subtitle)
                                .font(.system(size: 10))
                                .foregroundColor(Palette.muted)
                        }
                        Spacer()
                        Image(systemName: firmware == .mios ? "shippingbox.fill" : "arrow.uturn.backward.circle.fill")
                            .foregroundColor(firmware == .mios ? Palette.blue : Palette.amber)
                    }
                    Text(model.firmwareInfo[firmware] ?? "")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Palette.muted)
                    ActionButton(
                        title: firmware == .mios ? "刷入 mios-tft v1.3.0" : "回滚官方 2.5.15",
                        tint: firmware == .mios ? Palette.blue : Palette.amber,
                        enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy
                    ) {
                        pendingFlash = PendingFlash(displayName: firmware.title) {
                            model.flashBuiltin(firmware)
                        }
                    }
                }
                .padding(13)
                .background(GlassField(cornerRadius: 17))
            }

            ActionButton(title: "选择自定义固件…", tint: Palette.altButton, filled: false, enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy) {
                importingFirmware = true
            }

            if model.flashProgress > 0 {
                ProgressBar(value: model.flashProgress, tint: Palette.blue, label: String(format: "传输 %.1f%%", model.flashProgress * 100))
            }
        }
    }

    // MARK: - 第 4 步：主题

    private var themeSection: some View {
        Card("4 · 主题槽位", subtitle: "MTH1 协议 / 8 个槽位 / EVA 战术蜂窝") {
            if model.catalog.slots.isEmpty {
                Text("连上车机后自动读取主题目录")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.muted)
            } else {
                ForEach(model.catalog.slots) { slot in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("#\(slot.slot) \(slot.title.isEmpty ? "（空）" : slot.title)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(slot.used ? Palette.text : Palette.muted)
                            Text(slot.used ? "\(slot.slug) · \(slot.size) B" : "未使用")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Palette.muted)
                        }
                        Spacer()
                        if slot.used {
                            Button { model.selectTheme(slot.slot) } label: {
                                Text("显示")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Palette.blue.opacity(0.14)))
                            }
                            .foregroundColor(Palette.blue)
                            .buttonStyle(.plain)

                            Button { slotPendingDeletion = slot } label: {
                                Text("删除")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Palette.red.opacity(0.12)))
                            }
                            .foregroundColor(Palette.red)
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(11)
                    .background(GlassField(cornerRadius: 14))
                    .disabled(model.phase.isBusy || model.themeBusy)
                }
            }

            HStack(spacing: 10) {
                ActionButton(title: "上传内置 EVA 主题", tint: Palette.blue, enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy) {
                    model.uploadBundledTheme()
                }
                ActionButton(title: "选择 .ntm…", tint: Palette.altButton, filled: false, enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy) {
                    importingTheme = true
                }
            }
            ActionButton(title: "刷新主题目录", tint: Palette.altButton, filled: false, enabled: model.hotspotReady && !model.phase.isBusy && !model.themeBusy) {
                model.loadThemeCatalog()
            }
            if model.themeBusy && model.themeProgress == 0 {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.75)
                    Text("正在执行主题操作，请稍候…")
                        .font(.system(size: 11))
                        .foregroundColor(Palette.muted)
                }
            }
            if model.themeProgress > 0 {
                ProgressBar(value: model.themeProgress, tint: Palette.green, label: String(format: "上传 %.1f%%", model.themeProgress * 100))
            }
        }
    }

    private var logSection: some View {
        Card("运行日志", subtitle: "本机连接与协议步骤") {
            LogConsole(logs: model.logs)
        }
    }

    private var footnote: some View {
        Text("刷机有风险：请保持车辆通电、手机不要切后台。本工具只做本机 BLE + Wi-Fi 直连，不经过任何服务器。")
            .font(.system(size: 10))
            .foregroundColor(Palette.muted.opacity(0.85))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
    }
}

#Preview {
    ContentView()
}
