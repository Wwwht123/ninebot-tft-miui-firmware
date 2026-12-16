import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var model = ThemeViewModel()
    @State private var showFilePicker = false

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                fileSection
                progressSection
                slotsSection
                warningSection
            }
            .navigationTitle("米系主题上传")
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [UTType.data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        model.handlePickedFile(result: .success(url))
                    }
                case .failure(let error):
                    model.handlePickedFile(result: .failure(error))
                }
            }
            .alert(
                "操作出错",
                isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { if !$0 { model.errorMessage = nil } }
                )
            ) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .confirmationDialog(
                "确认删除这个主题？",
                isPresented: Binding(
                    get: { model.pendingDeleteSlot != nil },
                    set: { if !$0 { model.pendingDeleteSlot = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let slot = model.pendingDeleteSlot {
                    Button("删除槽位 #\(slot.id)「\(slot.title)」", role: .destructive) {
                        model.delete(slot: slot)
                    }
                }
                Button("取消", role: .cancel) {
                    model.pendingDeleteSlot = nil
                }
            }
        }
    }

    private var connectionSection: some View {
        Section {
            TextField("车机 IP，例如 192.168.49.1", text: $model.host)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            HStack {
                Button {
                    model.testConnection()
                } label: {
                    Label("测试连接", systemImage: "network")
                }
                .disabled(model.isBusy || model.host.isEmpty)

                Spacer()

                Button {
                    model.refreshCatalog()
                } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }
                .disabled(model.isBusy || model.host.isEmpty)
            }
        } header: {
            Text("车机连接")
        } footer: {
            Text("iPhone 必须先连上车机 Wi‑Fi / Wi‑Fi Direct 热点。米系主题服务端口为 TCP/UDP 16869；如果刚刷完机，需要重新连接车机热点。")
        }
    }

    private var fileSection: some View {
        Section {
            Button {
                showFilePicker = true
            } label: {
                Label("选择 .ntm 主题文件", systemImage: "folder")
            }
            .disabled(model.isBusy)

            if let theme = model.pickedTheme {
                VStack(alignment: .leading, spacing: 6) {
                    Text(theme.title)
                        .font(.headline)
                    Text("文件：\(model.pickedFileName ?? "")")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Slug：\(theme.slug)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("\(theme.totalBytes) B · CRC32 \(String(format: "0x%08X", theme.fullCRC32))")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)

                Button {
                    model.uploadTheme()
                } label: {
                    Label("上传并启用", systemImage: "arrow.up.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canUpload)
            } else if let fileName = model.pickedFileName {
                Text(fileName)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        } header: {
            Text("NTM 主题包")
        } footer: {
            Text("仅支持米系 mios-tft 的 .ntm 主题，最大 384 KB、854×480、NTM1/ABI 1。不能上传 .nbui 皮肤插件。")
        }
    }

    private var progressSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if model.isBusy {
                        ProgressView()
                    }
                    Text(model.statusText)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                if let progress = model.progress {
                    ProgressView(value: progress) {
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var slotsSection: some View {
        Section {
            if let catalog = model.catalog {
                HStack {
                    Text("当前槽位")
                    Spacer()
                    Text("#\(catalog.activeSlot)")
                        .font(.headline.monospacedDigit())
                    stateBadge(catalog.activeState)
                }

                ForEach(catalog.slots.filter(\.used)) { slot in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("#\(slot.id) \(slot.title)")
                                .font(.subheadline.weight(.semibold))
                            if slot.id == catalog.activeSlot {
                                Text("使用中")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.green.opacity(0.18))
                                    .foregroundColor(.green)
                                    .clipShape(Capsule())
                            }
                            Spacer()
                        }

                        Text("\(slot.slug) · \(slot.size) B · \(String(format: "%08X", slot.crc32))")
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)

                        HStack {
                            Button {
                                model.select(slot: slot)
                            } label: {
                                Label("启用", systemImage: "checkmark.circle")
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isBusy || slot.id == catalog.activeSlot)

                            Button(role: .destructive) {
                                model.pendingDeleteSlot = slot
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isBusy || slot.id == catalog.activeSlot)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if catalog.slots.allSatisfy({ !$0.used }) {
                    Text("车机中还没有外部主题。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                Text("尚未读取目录。连接车机后点“刷新列表”。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("车机主题槽位")
        }
    }

    private var warningSection: some View {
        Section {
            Label("上传前让车辆停稳、车速归零，否则车机安全锁会返回 status=2。", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundColor(.orange)
            Label("新主题会进入试跑保护；若仪表异常重启，车机通常会自动回退内置主题。", systemImage: "shield")
                .font(.caption)
                .foregroundColor(.secondary)
            Label("提交时断网会提示“结果待确认”，请先刷新目录，不要盲目重复上传。", systemImage: "wifi.exclamationmark")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func stateBadge(_ state: Int) -> some View {
        let text: String
        let color: Color
        switch state {
        case 1:
            text = "试跑中"
            color = .orange
        case 2:
            text = "已启用"
            color = .green
        case 3:
            text = "已回退"
            color = .red
        default:
            text = "状态 \(state)"
            color = .secondary
        }

        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .foregroundColor(color)
            .clipShape(Capsule())
    }
}

#Preview {
    ContentView()
}
