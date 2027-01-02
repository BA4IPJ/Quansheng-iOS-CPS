import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct IdentifiedFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityViewController: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 文档选择器（fileImporter 在部分 iOS 版本上点击文件无响应，改用 UIDocumentPicker）
struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        vc.delegate = context.coordinator
        vc.allowsMultipleSelection = false
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void
        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            NSLog("[Import] DocumentPicker 选中: %@", urls.first?.lastPathComponent ?? "?")
            if let url = urls.first { onPick(url) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            NSLog("[Import] DocumentPicker 取消")
            onCancel()
        }
    }
}

struct DeviceView: View {
    @EnvironmentObject private var app: AppModel
    @StateValue private var showRebootConfirm = false
    @StateValue private var handshaking = false
    @StateValue private var exportFile: IdentifiedFile?
    @StateValue private var showImporter = false

    static let filenameStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private var controller: RadioController { app.controller }
    private var radio: RadioManager { app.controller.radio }

    var body: some View {
        NavigationStack {
            List {
                statusSection
                if radio.isConnected {
                    deviceSection
                    actionSection
                    dataSection
                }
                discoverSection
                logSection
            }
            .navigationTitle(L10n.s("device.page_title", "设备"))
            .task(id: radio.isReady) {
                guard radio.isReady, radio.isConnected, controller.sessionInfo == nil,
                      !handshaking, !controller.autoHandshakeTried else { return }
                controller.autoHandshakeTried = true
                await runHandshake()
            }
            .confirmationDialog(L10n.s("device.reboot_confirm", "确定重启对讲机吗？"), isPresented: $showRebootConfirm, titleVisibility: .visible) {
                Button(L10n.s("device.reboot", "重启对讲机"), role: .destructive) { reboot() }
                Button(L10n.s("common.cancel", "取消"), role: .cancel) {}
            }
            .sheet(item: $exportFile) { file in
                ActivityViewController(items: [file.url])
            }
            .sheet(isPresented: $showImporter) {
                DocumentPicker { url in
                    NSLog("[Import] 开始读取文件: %@", url.lastPathComponent)
                    Task {
                        controller.isBusy = true
                        defer { controller.isBusy = false }
                        do {
                            let data = try Data(contentsOf: url)
                            NSLog("[Import] 读取到 %d 字节", data.count)
                            // 自动识别：JSON 配置 / 整机镜像(.dat/.qs)
                            let isJson = data.first == UInt8(ascii: "{") || data.first == 0xEF
                            if isJson {
                                let r = try await RadioTransfer.importDocument(data, into: controller)
                                NSLog("[Import(JSON)] applied=%d skipped=%d", r.applied, r.skipped)
                                controller.addLog(L10n.formatOr("device.import_json_log", "导入 JSON 完成：应用 {} 项，跳过 {} 项。点「写入修改」写回对讲机", ["\(r.applied)", "\(r.skipped)"]))
                                let msg = r.applied > 0
                                    ? (r.skipped > 0
                                       ? L10n.formatOr("device.import_json_done_a", "已导入 {} 项到缓存，{} 项跳过，点「写入修改」写回对讲机", ["\(r.applied)", "\(r.skipped)"])
                                       : L10n.formatOr("device.import_json_done_b", "已导入 {} 项到缓存，点「写入修改」写回对讲机", ["\(r.applied)"]))
                                    : L10n.formatOr("device.import_json_nothing", "没有可应用的数据（{} 项被跳过）", ["\(r.skipped)"])
                                app.alertMessage = msg
                            } else {
                                let r = RadioTransfer.importQsImage(data, into: controller)
                                NSLog("[Import(dat)] dirtyPages=%d span=%d", r.dirty, r.span)
                                controller.addLog(L10n.formatOr("device.import_image_log", "导入整机备份完成：{} 页待写回。点「写入修改」写回对讲机", ["\(r.dirty)"]))
                                app.alertMessage = r.dirty > 0
                                    ? L10n.formatOr("device.import_image_done", "已导入整机备份，{} 页待写回，点「写入修改」恢复到对讲机", ["\(r.dirty)"])
                                    : L10n.s("device.import_image_nochange", "备份内容与当前数据一致，无需写入")
                            }
                        } catch {
                            NSLog("[Import] 异常: %@", error.localizedDescription)
                            controller.addLog(L10n.formatOr("device.import_failed_log", "导入失败: {}", [error.localizedDescription]))
                            app.alertMessage = L10n.formatOr("device.import_failed", "导入失败：{}", [error.localizedDescription])
                        }
                    }
                } onCancel: {
                    NSLog("[Import] 用户取消选择")
                }
            }
        }
    }

    // MARK: 状态

    private var statusSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: radio.isConnected ? "antenna.radiowaves.left.and.right.circle.fill" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 34))
                    .foregroundStyle(radio.isConnected ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(radio.isConnected ? (radio.connectedName ?? L10n.s("device.connected", "已连接")) : radio.statusText)
                        .font(.headline)
                    if radio.isConnected {
                        HStack(spacing: 6) {
                            if controller.isProtocolReady {
                                StatusPill(text: L10n.s("device.protocol_ready", "协议已握手"), color: .green)
                            } else {
                                StatusPill(text: L10n.s("device.handshaking", "等待握手"), color: .orange)
                            }
                            Text(radio.gattSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(radio.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if radio.isConnected {
                    Button(L10n.s("device.disconnect", "断开")) {
                        radio.disconnect()
                        controller.resetSession()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if radio.isConnecting {
                    ProgressView()
                }
            }
            .padding(.vertical, 4)

            if !radio.isConnected && !radio.isScanning && !radio.isConnecting {
                Button {
                    radio.startScan()
                } label: {
                    Label(L10n.s("device.scan", "扫描附近设备"), systemImage: "wifi")
                }
            }
            if radio.isScanning {
                HStack { ProgressView(); Text(L10n.s("device.scanning", "正在扫描附近设备…")).foregroundStyle(.secondary) }
            }
        } header: {
            Text(L10n.s("device.connection", "连接"))
        }
    }

    // MARK: 发现的设备

    @ViewBuilder
    private var discoverSection: some View {
        if !radio.discovered.isEmpty {
            Section {
                ForEach(radio.discovered) { dev in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.name).font(.body.weight(.medium))
                            Text(dev.id.uuidString.prefix(8) + "  RSSI \(dev.rssi) dBm")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.s("device.connect", "连接")) {
                            radio.connect(dev)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            } header: {
                Text(L10n.s("device.discover_nearby_devices", "发现附近设备"))
            } footer: {
                Text(L10n.s("device.scan_tip", "请确认对讲机已开启蓝牙写频功能，并靠近手机"))
                    .font(.caption)
            }
        }
    }

    // MARK: 设备信息

    @ViewBuilder
    private var deviceSection: some View {
        Section {
            LabeledContent(L10n.s("device.model", "型号"), value: "UV-K10 Pro")
            LabeledContent(L10n.s("device.protocol", "协议"), value: controller.schema.deviceModel)
            LabeledContent(L10n.s("device.gatt_channel", "蓝牙通道"), value: radio.gattSummary)
            if let info = controller.sessionInfo {
                LabeledContent(L10n.s("device.firmware_version", "固件版本"), value: info.versionString.isEmpty ? "—" : info.versionString)
                if info.paramsVersion != 0 {
                    LabeledContent(L10n.s("device.params_version", "参数版本"), value: "\(info.paramsVersion)")
                }
            } else {
                HStack {
                    Text(L10n.s("device.firmware_version", "固件版本"))
                    Spacer()
                    Button(handshaking ? L10n.s("device.handshaking", "握手…") : L10n.s("device.handshake", "握手连接")) {
                        Task { await runHandshake() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(handshaking)
                }
            }
            LabeledContent(L10n.s("device.loaded_pages", "已读取数据"), value: "\(controller.store.pages.count) 页")
            LabeledContent(L10n.s("device.dirty_pages", "待写入修改"), value: "\(controller.store.dirtyCount) 页")
            if let t = controller.lastReadTime {
                LabeledContent(L10n.s("device.last_read", "上次读取"), value: t.formatted(date: .omitted, time: .standard))
            }
            if let t = controller.lastWriteTime {
                LabeledContent(L10n.s("device.last_write", "上次写入"), value: t.formatted(date: .omitted, time: .standard))
            }
        } header: {
            Text(L10n.s("device.device_info", "设备信息"))
        }
    }

    // MARK: 操作

    private var actionSection: some View {
        Section {
            Button {
                Task {
                    do { try await controller.readAll() } catch { app.alertMessage = error.localizedDescription }
                }
            } label: {
                Label(L10n.s("device.read_data", "读取设备数据"), systemImage: "square.and.arrow.down")
            }
            .disabled(controller.isBusy)

            Button {
                Task {
                    do { try await controller.writeDirty() } catch { app.alertMessage = error.localizedDescription }
                }
            } label: {
                Label(L10n.formatOr("device.write_data", "写入修改 ({})", ["\(controller.store.dirtyCount)"]), systemImage: "square.and.arrow.up")
            }
            .disabled(controller.isBusy || controller.store.dirtyCount == 0)

            Button {
                do {
                    let data = try RadioTransfer.exportDocument(controller: controller)
                    let stamp = DeviceView.filenameStamp.string(from: Date())
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("UVK10Pro-\(stamp).json")
                    try data.write(to: url)
                    exportFile = IdentifiedFile(url: url)
                } catch { app.alertMessage = error.localizedDescription }
            } label: {
                Label(L10n.s("device.export_config", "导出配置"), systemImage: "square.and.arrow.up.on.square")
            }
            .disabled(controller.isBusy || controller.store.pages.isEmpty)

            Button {
                do {
                    let data = RadioTransfer.exportQsImage(controller: controller)
                    let stamp = DeviceView.filenameStamp.string(from: Date())
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("UV-K10Pro-\(stamp).dat")
                    try data.write(to: url)
                    exportFile = IdentifiedFile(url: url)
                } catch { app.alertMessage = error.localizedDescription }
            } label: {
                Label(L10n.s("device.export_dat", "导出整机备份 (.dat)"), systemImage: "archivebox")
            }
            .disabled(controller.isBusy || controller.store.pages.isEmpty)

            Button {
                NSLog("[Import] 点击导入按钮，打开选择器")
                showImporter = true
            } label: {
                Label(L10n.s("device.import_config", "导入配置"), systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(controller.isBusy)

            Button(role: .destructive) {
                showRebootConfirm = true
            } label: {
                Label(L10n.s("device.reboot", "重启对讲机"), systemImage: "power")
            }
        } header: {
            Text(L10n.s("device.operations", "操作"))
        }
    }

    // MARK: 数据入口

    private var dataSection: some View {
        Section {
            NavigationLink {
                ChannelListView()
            } label: {
                Label(L10n.s("tab.channel", "信道"), systemImage: "list.number")
            }
            NavigationLink {
                VfoListView()
            } label: {
                Label(L10n.s("tab.frequency_mode", "频率模式"), systemImage: "dial.high")
            }
            NavigationLink {
                FunctionSettingsView()
            } label: {
                Label(L10n.s("tab.function_settings", "功能设置"), systemImage: "slider.horizontal.3")
            }
            NavigationLink {
                TemplatesView()
            } label: {
                Label(L10n.s("tabs.template", "模板"), systemImage: "doc.on.doc")
            }
        } header: {
            Text(L10n.s("device.data_config", "数据配置"))
        } footer: {
            Text(L10n.s("device.data_tip", "进入各页面会自动读取所需数据；修改后回到本页点击“写入修改”写入对讲机"))
                .font(.caption)
        }
    }

    // MARK: 日志

    private var logSection: some View {
        Section {
            NavigationLink {
                LogsView()
            } label: {
                Label(L10n.s("settings.io_log_entry", "读写失败日志"), systemImage: "doc.text.magnifyingglass")
            }
            if let last = controller.logs.last {
                Text(last)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        } header: {
            Text(L10n.s("device.log", "调试日志"))
        }
    }

    // MARK: 操作实现

    private func runHandshake() async {
        guard !handshaking else { return }
        handshaking = true
        defer { handshaking = false }
        do {
            _ = try await controller.handshake()
        } catch {
            controller.addLog(L10n.formatOr("device.handshake_failed_log", "握手失败: {}", [error.localizedDescription]))
            app.alertMessage = L10n.formatOr("device.handshake_failed", "握手失败：{}", [error.localizedDescription])
        }
    }

    private func reboot() {
        Task {
            do {
                try await controller.rebootDevice()
                radio.disconnect()
                app.alertMessage = L10n.s("device.reboot_sent", "已发送重启指令")
            } catch { app.alertMessage = error.localizedDescription }
        }
    }
}

struct LogsView: View {
    @EnvironmentObject private var app: AppModel
    @StateValue private var copied = false
    var body: some View {
        List {
            if app.controller.logs.isEmpty {
                Text(L10n.s("settings.io_log_empty", "暂无日志")).foregroundStyle(.secondary)
            }
            ForEach(Array(app.controller.logs.enumerated().reversed()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle(L10n.s("settings.io_log_title", "读写日志"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(copied ? L10n.s("common.copied", "已复制") : L10n.s("common.copy", "复制")) {
                    UIPasteboard.general.string = app.controller.logs.joined(separator: "\n")
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                }
                .disabled(app.controller.logs.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(L10n.s("settings.io_log_clear", "清空")) { app.controller.logs.removeAll() }
            }
        }
    }
}
