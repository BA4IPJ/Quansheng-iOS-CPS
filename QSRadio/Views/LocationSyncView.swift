import SwiftUI

struct LocationSyncView: View {
    @EnvironmentObject private var app: AppModel
    @DefaultsValue("aprs.callsignOverride") private var callsignOverride: String = ""

    private var loc: LocationSyncManager { app.location }
    private var controller: RadioController { app.controller }
    private let intervalOptions: [Double] = [5, 10, 15, 30, 60, 120, 300]

    var body: some View {
        NavigationStack {
            List {
                statusSection
                controlSection
                identitySection
                permissionSection
            }
            .navigationTitle(L10n.s("location_sync.page_title", "定位同步"))
            .onAppear {
                // 同步时确保权限状态最新
            }
        }
    }

    // MARK: 状态

    private var statusSection: some View {
        Section {
            HStack {
                Image(systemName: loc.isSyncing ? "location.fill" : "location.slash")
                    .font(.title2)
                    .foregroundStyle(loc.isSyncing ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(loc.isSyncing ? L10n.s("location_sync.running", "同步中") : L10n.s("location_sync.stopped", "未启动"))
                        .font(.headline)
                    Text(controller.radio.isConnected ? L10n.s("device.connected", "已连接") : L10n.s("device.disconnected", "未连接"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loc.isSyncing { ProgressView() }
            }
            if let location = loc.lastLocation {
                LabeledContent(L10n.s("location_sync.latitude", "纬度"), value: String(format: "%.6f°", location.coordinate.latitude))
                LabeledContent(L10n.s("location_sync.longitude", "经度"), value: String(format: "%.6f°", location.coordinate.longitude))
                LabeledContent(L10n.s("location_sync.accuracy", "定位精度"), value: String(format: "±%.0f m", location.horizontalAccuracy))
                LabeledContent(L10n.s("location_sync.altitude", "海拔"), value: String(format: "%.1f m", location.altitude))
            } else {
                LabeledContent(L10n.s("location_sync.latest_position", "最近位置"), value: "—")
            }
            LabeledContent(L10n.s("location_sync.sent_label", "已发送次数"), value: "\(loc.sentCount)")
            if let last = loc.lastSentAt {
                LabeledContent(L10n.s("location_sync.last_sent", "上次发送"), value: last.formatted(date: .omitted, time: .standard))
            }
            if let err = loc.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(L10n.s("location_sync.status", "同步状态"))
        } footer: {
            Text(L10n.s("location_sync.tip", "同步时会把当前 GPS 坐标编码为 K8 固定 DMS 格式并通过蓝牙上报给对讲机，用于 APRS 位置信标。支持后台定位。"))
        }
    }

    // MARK: 控制

    private var controlSection: some View {
        Section {
            Picker(L10n.s("location_sync.interval", "发送间隔"), selection: Binding(
                get: { Int(loc.interval) },
                set: { loc.interval = TimeInterval($0) }
            )) {
                ForEach(intervalOptions, id: \.self) { sec in
                    Text(L10n.formatOr("location_sync.interval_seconds", "{} 秒", ["\(Int(sec))"])).tag(Int(sec))
                }
            }
            .disabled(loc.isSyncing)

            Button {
                toggleSync()
            } label: {
                Label(loc.isSyncing ? L10n.s("location_sync.stop", "停止") : L10n.s("location_sync.start", "启动"),
                      systemImage: loc.isSyncing ? "stop.circle.fill" : "play.circle.fill")
                    .frame(maxWidth: .infinity)
                    .font(.headline)
            }
            .buttonStyle(.borderedProminent)
            .tint(loc.isSyncing ? .red : .accentColor)
        } header: {
            Text(L10n.s("location_sync.control", "控制"))
        }
    }

    // MARK: 呼号设置

    private var identitySection: some View {
        let id = controller.aprsIdentity()
        return Section {
            LabeledContent(L10n.s("location_sync.self_callsign", "本机呼号"), value: "\(id.source.call)-\(id.source.ssid)")
            LabeledContent(L10n.s("location_sync.target_callsign", "目标呼号"), value: "\(id.target.call)-\(id.target.ssid)")
            LabeledContent(L10n.s("location_sync.path", "中继路径"), value: id.path.isEmpty ? "—" : id.path.map { $0.ssid > 0 ? "\($0.call)-\($0.ssid)" : $0.call }.joined(separator: ","))
            TextField(L10n.s("location_sync.callsign_override", "呼号覆盖（留空则使用对讲机内设置）"), text: $callsignOverride)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
        } header: {
            Text(L10n.s("location_sync.aprs_identity", "APRS 身份"))
        } footer: {
            Text(L10n.s("location_sync.identity_tip", "呼号与路径来自对讲机 APRS 基本设置，请先在设备页读取数据。"))
                .font(.caption)
        }
    }

    // MARK: 权限

    private var permissionSection: some View {
        Section {
            switch loc.authStatus {
            case .authorizedAlways:
                Label(L10n.s("location_sync.auth_always", "已授权始终允许定位"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .authorizedWhenInUse:
                Label(L10n.s("location_sync.auth_when_in_use", "已授权使用期间定位"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .denied, .restricted:
                Button(L10n.s("location_sync.open_settings", "前往系统设置开启定位权限")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            default:
                Button(L10n.s("location_sync.request_permission", "请求定位权限")) {
                    loc.requestPermission()
                }
            }
        } header: {
            Text(L10n.s("location_sync.permission", "定位权限"))
        }
    }

    private func toggleSync() {
        if loc.isSyncing {
            loc.stop()
            return
        }
        guard controller.radio.isConnected else {
            app.alertMessage = L10n.s("location_sync.need_connect", "请先连接设备后再启动定位同步")
            return
        }
        guard controller.isProtocolReady else {
            app.alertMessage = L10n.s("location_sync.need_handshake", "请先完成设备握手（在设备页等待握手成功）")
            return
        }
        let ok = loc.start()
        if !ok, let err = loc.lastError {
            app.alertMessage = err
        }
    }
}
