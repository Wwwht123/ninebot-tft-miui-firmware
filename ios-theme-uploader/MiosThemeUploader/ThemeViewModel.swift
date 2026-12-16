import Foundation
import SwiftUI

@MainActor
final class ThemeViewModel: ObservableObject {
    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: Self.hostKey) }
    }

    @Published var pickedFileName: String?
    @Published var pickedTheme: NTMTheme?
    @Published var pickedData: Data?

    @Published var isBusy = false
    @Published var statusText = "等待连接"
    @Published var progress: Double?
    @Published var catalog: ThemeCatalog?
    @Published var errorMessage: String?
    @Published var noticeMessage: String?
    @Published var pendingDeleteSlot: ThemeSlot?

    private static let hostKey = "mios.lastHost"

    init() {
        host = UserDefaults.standard.string(forKey: Self.hostKey) ?? "192.168.49.1"
    }

    var canUpload: Bool {
        !isBusy && pickedTheme != nil && pickedData != nil && !host.isEmpty
    }

    func handlePickedFile(result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let needsStop = url.startAccessingSecurityScopedResource()
            defer {
                if needsStop { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let data = try Data(contentsOf: url)
                let theme = try NTMTheme(data: data)
                pickedData = data
                pickedTheme = theme
                pickedFileName = url.lastPathComponent
                errorMessage = nil
                statusText = "已校验：\(theme.title)"
            } catch {
                pickedData = nil
                pickedTheme = nil
                pickedFileName = url.lastPathComponent
                errorMessage = error.localizedDescription
            }

        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    func testConnection() {
        runBusy(title: "正在连接 16869 主题服务…") { client in
            try client.testConnection()
            return .message("连接成功，主题服务响应正常")
        }
    }

    func refreshCatalog() {
        runBusy(title: "正在读取主题目录…") { client in
            return .catalog(try client.fetchCatalog())
        }
    }

    func uploadTheme() {
        guard let theme = pickedTheme, let data = pickedData else { return }
        let host = self.host

        isBusy = true
        errorMessage = nil
        noticeMessage = nil
        progress = 0
        statusText = "准备上传 \(theme.title)…"

        Task.detached { [weak self] in
            do {
                let client = MTHClient(host: host)
                let slot = try client.upload(theme, data: data, force: true) { sent, total, text in
                    Task { @MainActor [weak self] in
                        self?.progress = total > 0 ? Double(sent) / Double(total) : nil
                        self?.statusText = text
                    }
                }

                let catalog = try? client.fetchCatalog()
                await MainActor.run {
                    self?.isBusy = false
                    self?.progress = 1
                    self?.catalog = catalog
                    if let catalog {
                        if catalog.activeState == 1 {
                            self?.statusText = "已上传到槽位 #\(slot)，进入试跑保护；主表盘稳定运行后会自动转正。"
                        } else if catalog.activeState == 2 {
                            self?.statusText = "上传完成，主题已启用（槽位 #\(slot)）。"
                        } else if catalog.activeState == 3 {
                            self?.statusText = "已上传到槽位 #\(slot)，但车机临时回退了内置主题，可在列表中重试启用。"
                        } else {
                            self?.statusText = "上传完成（槽位 #\(slot)），请查看车机屏幕。"
                        }
                    } else {
                        self?.statusText = "上传完成（槽位 #\(slot)），目录刷新超时，请手动刷新。"
                    }
                }
            } catch {
                await MainActor.run {
                    self?.isBusy = false
                    self?.progress = nil
                    self?.errorMessage = error.localizedDescription
                    self?.statusText = "上传失败"
                }
            }
        }
    }

    func select(slot: ThemeSlot) {
        let slotID = slot.id
        runBusy(title: "正在切换到 \(slot.title)…") { client in
            try client.select(slot: slotID)
            if let catalog = try? client.fetchCatalog() {
                return .catalog(catalog)
            }
            return .message("已发送切换指令，车机进入试跑保护")
        }
    }

    func delete(slot: ThemeSlot) {
        let slotID = slot.id
        runBusy(title: "正在删除槽位 #\(slotID)…") { client in
            try client.delete(slot: slotID)
            if let catalog = try? client.fetchCatalog() {
                return .catalog(catalog)
            }
            return .message("已删除槽位 #\(slotID)")
        }
        pendingDeleteSlot = nil
    }

    private enum BusyResult {
        case message(String)
        case catalog(ThemeCatalog)
    }

    private func runBusy(
        title: String,
        work: @escaping (MTHClient) throws -> BusyResult
    ) {
        let host = self.host
        isBusy = true
        errorMessage = nil
        noticeMessage = nil
        progress = nil
        statusText = title

        Task.detached { [weak self] in
            do {
                let client = MTHClient(host: host)
                let result = try work(client)
                await MainActor.run {
                    self?.isBusy = false
                    switch result {
                    case .catalog(let catalog):
                        self?.catalog = catalog
                        self?.statusText = "目录已刷新：当前槽位 #\(catalog.activeSlot)"
                    case .message(let text):
                        self?.statusText = text
                    }
                }
            } catch {
                await MainActor.run {
                    self?.isBusy = false
                    self?.errorMessage = error.localizedDescription
                    self?.statusText = "操作失败"
                }
            }
        }
    }
}
