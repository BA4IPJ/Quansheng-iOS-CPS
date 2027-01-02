import Foundation
import CoreBluetooth
import Combine

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let peripheral: CBPeripheral

    /// 名称看起来像对讲机的设备优先靠前显示（仅排序，不做过滤）
    var isLikelyRadio: Bool {
        let n = name.uppercased()
        return ["QS", "QUANSHENG", "泉盛", "UV", "K10", "K8", "K82", "UV5", "WALKIE", "RADIO"].contains { n.contains($0) }
    }
}

enum RadioError: LocalizedError {
    case bluetoothUnavailable
    case notConnected
    case notReady
    case busy
    case timeout(UInt16)
    case writeFailed(String)
    case readMismatch(String)
    case protocolError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable: return L10n.s("error.bluetooth_unavailable", "蓝牙不可用，请检查蓝牙开关或权限")
        case .notConnected: return L10n.s("error.not_connected", "对讲机未连接")
        case .notReady: return L10n.s("error.not_ready", "蓝牙服务/特征尚未就绪")
        case .busy: return L10n.s("error.busy", "上一条请求尚未完成")
        case let .timeout(t): return L10n.formatOr("error.timeout", "等待响应超时 (type={})", ["\(t)"])
        case let .writeFailed(s): return L10n.formatOr("error.write_failed", "写入失败: {}", [s])
        case let .readMismatch(s): return L10n.formatOr("error.read_mismatch", "读取数据异常: {}", [s])
        case let .protocolError(s): return L10n.formatOr("error.protocol_error", "协议错误: {}", [s])
        case .cancelled: return L10n.s("error.cancelled", "已取消")
        }
    }
}

/// 真机自适应的 BLE 传输参数（分片、CRC 范围、写特征等）
struct TransportProfile {
    let writeUUID: String
    let withResponse: Bool
    let chunkSize: Int
    let crcScope: K8FrameCodec.CrcScope
    let flagByte: UInt8
    let timeMode: Int

    var summary: String {
        "写=\(writeUUID) \(withResponse ? "withResp" : "noResp") 分片=\(chunkSize)B CRC=\(crcScope.label) flag8=\(flagByte) timeMode=\(timeMode)"
    }
}

/// K8 (UV-K10 Pro) BLE GATT：
/// service 0000ff12-0000-1000-8000-00805f9b34fb
/// 写特征 0000fff2；通知特征 0000fff3；使能通知特征 0000fff1
final class RadioManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "FF12")
    static let writeCharUUID = CBUUID(string: "FFF2")
    static let notifyCharUUID = CBUUID(string: "FFF3")
    static let enableCharUUID = CBUUID(string: "FFF1")

    @Published var isScanning = false
    @Published var isConnecting = false
    @Published var isConnected = false
    @Published var isReady = false

/// 蓝牙连接状态（存枚举，界面读取时实时取当前语言翻译，切语言立即刷新）
enum BLEStatus: Equatable {
    case unknown, disconnected, scanning, connected
    case connecting(String), connectTimeout, connectFailed(String)
    case blePermission, openBluetoothFirst, bleUnsupported, bleInitializing, bleUnavailable
    case turnOnBluetooth, blePermissionDenied, bleUnsupportedLE
    case discoveringServices, disconnected2, serviceNotFound

    var text: String {
        switch self {
        case .unknown: return L10n.s("status.unknown", "未知")
        case .disconnected: return L10n.s("status.disconnected", "未连接")
        case .scanning: return L10n.s("device.scanning", "正在扫描附近设备…")
        case .connected: return L10n.s("status.connected", "已连接")
        case .connecting(let n): return L10n.formatOr("status.connecting", "正在连接 {}…", [n])
        case .connectTimeout: return L10n.s("status.connect_timeout", "连接超时，请靠近对讲机后重试")
        case .connectFailed(let r): return L10n.formatOr("status.connect_failed", "连接失败: {}", [r])
        case .blePermission: return L10n.s("status.ble_permission", "蓝牙权限未授予，请到 设置 → 隐私与安全性 → 蓝牙 中允许本 App")
        case .openBluetoothFirst: return L10n.s("status.open_bluetooth_first", "请先开启系统蓝牙")
        case .bleUnsupported: return L10n.s("status.ble_unsupported", "设备不支持蓝牙")
        case .bleInitializing: return L10n.s("status.ble_initializing", "蓝牙初始化中，请稍后重试")
        case .bleUnavailable: return L10n.s("status.ble_unavailable", "蓝牙不可用")
        case .turnOnBluetooth: return L10n.s("status.turn_on_bluetooth", "请开启蓝牙")
        case .blePermissionDenied: return L10n.s("status.ble_permission_denied", "蓝牙权限未授予")
        case .bleUnsupportedLE: return L10n.s("status.ble_unsupported_le", "设备不支持蓝牙低功耗")
        case .discoveringServices: return L10n.s("status.discovering_services", "已连接，发现服务中…")
        case .disconnected2: return L10n.s("status.disconnected2", "连接已断开")
        case .serviceNotFound: return L10n.s("status.service_not_found", "未找到写频服务/特征，可能不是 UV-K10 Pro")
        }
    }
}

enum GattState: Equatable {
    case none, discoveringServices, discoveringChars, notReady
    case subscribing(String), ready(String)

    var text: String {
        switch self {
        case .none: return "—"
        case .discoveringServices: return L10n.s("status.discovering", "发现服务中…")
        case .discoveringChars: return L10n.s("status.discovering_chars", "发现特征…")
        case .notReady: return L10n.s("status.gatt_not_ready", "未就绪(未找到写频特征)")
        case .subscribing(let c): return L10n.formatOr("status.gatt_subscribing", "启用通知({})…", [c])
        case .ready(let c): return L10n.formatOr("status.gatt_ready", "就绪({})", [c])
        }
    }
}

    @Published var statusState: BLEStatus = .disconnected
    @Published var bleStateCode: String = "unknown"
    var statusText: String { statusState.text }
    var bluetoothStateText: String {
        switch bleStateCode {
        case "on": return L10n.s("status.ble_on", "蓝牙已开启")
        case "off": return L10n.s("status.ble_off", "蓝牙已关闭")
        case "unauth": return L10n.s("status.unauthorized", "未授权")
        case "unsupported": return L10n.s("status.unsupported", "不支持")
        case "na": return L10n.s("status.na", "不可用")
        default: return L10n.s("status.unknown", "未知")
        }
    }
    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedName: String?
    /// GATT 发现/就绪的简短状态，直接显示在设备页，便于排查连接问题
    @Published var gattState: GattState = .none
    var gattSummary: String { gattState.text }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChars: [CBCharacteristic] = []
    private var notifiedUUIDs: Set<CBUUID> = []
    private var channelSetupStarted = false
    private var readyScheduled = false
    private var writeLogEnabled = true

    /// UV-K10 Pro 真机同时暴露两个 GATT 服务：
    /// - FF12: FFF1(r) / FFF2(写) / FFF3(通知) —— Android BleGattProfile.k8 指定 FFF2 写、FFF3 通知
    /// - 5833FF01-...: 5833FF02(写) / 5833FF03(通知) —— 厂商私有服务
    /// Android 官方 App 的 _subscribeAllNotifications 会订阅**全部** notify/indicate 特征
    /// （FFF3 与 5833FF03 同时订阅），且绝不写 FFF1；照此实现才能收到 701 响应。
    private var ff12Write: CBCharacteristic?
    private var ff12Notify: CBCharacteristic?
    private var altWrite: CBCharacteristic?
    private var altNotify: CBCharacteristic?
    private var allNotifyChars: [CBCharacteristic] = []
    private var activeChannel = "—"
    private(set) var activeProfile = TransportProfile(writeUUID: "FFF2", withResponse: true, chunkSize: 20, crcScope: .fromOffset4, flagByte: 0, timeMode: 0)
    private var probeRXReceived = false
    var probeCompleted = false
    private var characteristicsExpected = 0
    private var characteristicsReceived = 0

    private var parser = K8FrameCodec.StreamParser()
    private var scanTimeoutTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var pendingConnectName: String?
    private var loggedAdServiceKeys: Set<String> = []
    private var pending: PendingRequest?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var writeToken: UUID?
    private var channelTask: Task<Void, Never>?
    private var pendingTimeoutTask: Task<Void, Never>?
    private var connectContinuation: CheckedContinuation<Void, Error>?

    /// 日志回调（UI 展示）
    var onLog: ((String) -> Void)?

    private final class PendingRequest {
        let id = UUID()
        let expect: UInt16
        let continuation: CheckedContinuation<K8Frame, Error>
        init(expect: UInt16, continuation: CheckedContinuation<K8Frame, Error>) {
            self.expect = expect
            self.continuation = continuation
        }
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    private func log(_ s: String) {
        print("[QSRadio] \(s)")
        onLog?(s)
    }

    // MARK: - 扫描 / 连接

    func startScan() {
        switch central.state {
        case .poweredOn:
            break
        case .unauthorized:
            statusState = .blePermission
            log("蓝牙未授权，无法扫描")
            return
        case .poweredOff:
            statusState = .openBluetoothFirst
            return
        case .unsupported:
            statusState = .bleUnsupported
            return
        case .unknown, .resetting:
            statusState = .bleInitializing
            return
        @unknown default:
            statusState = .bleUnavailable
            return
        }
        discovered.removeAll()
        peripherals.removeAll()
        loggedAdServiceKeys.removeAll()
        // 注意：不能按 service UUID 过滤扫描。对讲机广播包不一定携带 FF12，iOS 会严格按广播过滤导致扫不到设备；
        // Android 端为全量扫描。这里改为不过滤，连接后再通过 GATT 服务/特征匹配。
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
        statusState = .scanning
        log("开始扫描（全量广播）")
        // 15 秒自动停止
        scanTimeoutTask?.cancel()
        scanTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.isScanning { self.stopScan() }
        }
    }

    func stopScan() {
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
        if central.state == .poweredOn { central.stopScan() }
        isScanning = false
        statusState = .disconnected
    }

    func connect(_ device: DiscoveredDevice) {
        stopScan()
        connectTimeoutTask?.cancel()
        isConnecting = true
        pendingConnectName = device.name
        statusState = .connecting(device.name)
        log("开始连接 \(device.name)")
        peripheral = device.peripheral
        device.peripheral.delegate = self
        central.connect(device.peripheral, options: nil)
        connectTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, !Task.isCancelled, self.isConnecting else { return }
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.isConnecting = false
            self.statusState = .connectTimeout
            self.log("连接超时")
        }
    }

    func disconnect() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        cleanupConnection()
        statusState = .disconnected
    }

    private func cleanupConnection() {
        failPending(RadioError.cancelled)
        isConnected = false
        isReady = false
        isConnecting = false
        channelTask?.cancel()
        channelTask = nil
        writeChar = nil
        notifyChars = []
        notifiedUUIDs = []
        ff12Write = nil
        ff12Notify = nil
        altWrite = nil
        altNotify = nil
        allNotifyChars = []
        activeChannel = "—"
        probeCompleted = false
        probeRXReceived = false
        characteristicsExpected = 0
        characteristicsReceived = 0
        gattState = .none
        channelSetupStarted = false
        readyScheduled = false
        writeToken = nil
        parser.reset()
    }

    // MARK: - 发送/请求

    /// 真机传输参数探测：依次尝试写特征 / CRC 范围 / 请求标志 / 时间基准 / 分片，
    /// 只要任一组合让设备回传任意通知字节即视为命中，并据此配置后续通信参数。
    func probeTransport() async -> String? {
        guard isConnected, let p = peripheral else { return nil }
        probeCompleted = true
        let writes = [ff12Write, altWrite].compactMap { $0 }
        var cases: [(CBCharacteristic, Int, K8FrameCodec.CrcScope, UInt8, Int)] = []
        // 已验证命中组合优先
        if let first = writes.first {
            cases.append((first, 20, .fromOffset4, 0, 0))
        }
        for w in writes {
            for scope in [K8FrameCodec.CrcScope.payloadOnly, .fromOffset4, .fromHeader] {
                for flag in [UInt8(0), 1] {
                    for timeMode in [0, 1] {
                        cases.append((w, 20, scope, flag, timeMode))
                    }
                }
            }
            cases.append((w, 60, .fromOffset4, 1, 0))
            cases.append((w, 60, .fromHeader, 1, 0))
        }

        let now = UInt32(Date().timeIntervalSince1970)
        var index = 0
        for (w, chunk, crcScope, flag8, timeMode) in cases {
            index += 1
            guard isConnected else { return nil }
            parser.reset()
            probeRXReceived = false
            let type: CBCharacteristicWriteType = w.properties.contains(.write) ? .withResponse : .withoutResponse
            var payload = [UInt8](repeating: 0, count: 48)
            payload.putU32LE(UInt32.random(in: 1...UInt32.max), at: 0)
            let t: UInt32 = timeMode == 0 ? now : 0
            payload.putU32LE(t, at: 4)
            payload[8] = flag8
            let frame = K8FrameCodec.encode(type: K8MsgType.connectionRequest, payload: payload, crcScope: crcScope)
            log("探针#\(index) -> \(w.uuid.uuidString.prefix(8)) 分片=\(chunk) CRC=\(crcScope.label) flag8=\(flag8) time=\(t) crc=\(Array(frame[56..<58]).hexString())")
            var off = 0
            while off < frame.count {
                let end = min(frame.count, off + chunk)
                p.writeValue(Data(frame[off..<end]), for: w, type: type)
                off = end
                if off < frame.count { try? await Task.sleep(nanoseconds: 25_000_000) }
            }
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                if probeRXReceived { break }
            }
            if probeRXReceived {
                let profile = TransportProfile(
                    writeUUID: w.uuid.uuidString.uppercased(),
                    withResponse: type == .withResponse,
                    chunkSize: chunk,
                    crcScope: crcScope,
                    flagByte: flag8,
                    timeMode: timeMode
                )
                activeProfile = profile
                K8FrameCodec.crcScopeDefault = crcScope
                writeChar = w
                activeChannel = (w == ff12Write) ? "FF12" : "5833"
                gattState = .ready(activeChannel)
                log("探针命中 #\(index): \(profile.summary)")
                return profile.summary
            }
        }
        log("探针完成：所有组合均未收到设备通知")
        return nil
    }

    private var writeType: CBCharacteristicWriteType {
        guard let c = writeChar else { return .withoutResponse }
        return c.properties.contains(.write) ? .withResponse : .withoutResponse
    }

    func sendFrame(_ bytes: [UInt8]) async throws {
        guard isConnected, let p = peripheral, let c = writeChar else {
            throw isConnected ? RadioError.notReady : RadioError.notConnected
        }
        let type: CBCharacteristicWriteType = c.properties.contains(.write)
            ? (activeProfile.withResponse ? .withResponse : .withoutResponse)
            : .withoutResponse
        let sysMax = max(20, p.maximumWriteValueLength(for: type))
        let maxLen = min(sysMax, max(20, activeProfile.chunkSize))
        log("TX \(bytes.count)B -> \(c.uuid.uuidString) \(type == .withResponse ? "withResp" : "noResp") 分片上限=\(maxLen) 数据=\(bytes.hexString())")
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + maxLen)
            let chunk = Data(bytes[offset..<end])
            if type == .withResponse {
                try await writeChunkAwaitingResponse(chunk, to: c, peripheral: p)
            } else {
                p.writeValue(chunk, for: c, type: .withoutResponse)
            }
            offset = end
            // 分片之间稍作间隔，避免固件缓冲溢出（与 Android 端一致）
            if offset < bytes.count {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        if type == .withoutResponse {
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
    }

    /// 带响应的单次 GATT 写入，2 秒无回调则超时，避免请求挂死
    private func writeChunkAwaitingResponse(_ data: Data, to c: CBCharacteristic, peripheral p: CBPeripheral) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if self.writeContinuation != nil {
                // 上一次写入回调未返回，先让旧请求失败
                self.failPending(RadioError.busy)
            }
            let token = UUID()
            self.writeToken = token
            self.writeContinuation = cont
            p.writeValue(data, for: c, type: .withResponse)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.writeToken == token, let c2 = self.writeContinuation else { return }
                self.writeToken = nil
                self.writeContinuation = nil
                self.log("GATT 写入回调超时(2s)")
                c2.resume(throwing: RadioError.writeFailed(L10n.s("error.write_callback_timeout", "写入回调超时")))
            }
        }
    }

    /// 发送请求并等待指定类型的响应帧
    func request(expect: UInt16, frame: [UInt8], timeout: TimeInterval = 2.0) async throws -> K8Frame {
        guard isConnected else { throw RadioError.notConnected }
        guard isReady else { throw RadioError.notReady }
        if pending != nil { throw RadioError.busy }
        log("请求 type=\(expect) 帧长=\(frame.count)")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<K8Frame, Error>) in
                let req = PendingRequest(expect: expect, continuation: cont)
                self.pending = req
                self.pendingTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self, let cur = self.pending, cur.id == req.id else { return }
                    self.pending = nil
                    self.log("等待响应超时 type=\(expect)")
                    cur.continuation.resume(throwing: RadioError.timeout(expect))
                }
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.sendFrame(frame)
                    } catch {
                        await MainActor.run {
                            if let cur = self.pending, cur.id == req.id {
                                self.pending = nil
                                self.pendingTimeoutTask?.cancel()
                                cur.continuation.resume(throwing: error)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failPending(RadioError.cancelled)
            }
        }
    }

    private func failPending(_ error: Error) {
        pendingTimeoutTask?.cancel()
        if let p = pending {
            pending = nil
            p.continuation.resume(throwing: error)
        }
        writeToken = nil
        if let w = writeContinuation {
            writeContinuation = nil
            w.resume(throwing: error)
        }
    }

    private func handleIncoming(_ data: [UInt8]) {
        let frames = parser.feed(data)
        if frames.isEmpty {
            log("RX原始 \(data.count)B（未解析出完整帧）\(data.hexString())")
        }
        for frame in frames {
            log("RX type=\(frame.type) len=\(frame.payload.count) 数据=\(frame.payload.hexString())")
            if let p = pending, p.expect == frame.type {
                pending = nil
                pendingTimeoutTask?.cancel()
                p.continuation.resume(returning: frame)
            } else {
                log("收到未匹配的帧: \(frame.hexDescription)")
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate / CBPeripheralDelegate

extension RadioManager: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bleStateCode = "on"
            if statusState == .bleUnavailable || statusState == .unknown { statusState = .disconnected }
        case .poweredOff:
            bleStateCode = "off"
            statusState = .turnOnBluetooth
        case .unauthorized:
            bleStateCode = "unauth"
            statusState = .blePermissionDenied
        case .unsupported:
            bleStateCode = "unsupported"
            statusState = .bleUnsupportedLE
        default:
            bleStateCode = "na"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // 127 为无效 RSSI（通常表示该广播不可连接或无意义），跳过
        guard RSSI.intValue != 127, RSSI.intValue < 0 else { return }
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advName ?? L10n.s("status.unknown_device", "未知设备")
        peripherals[peripheral.identifier] = peripheral
        // 诊断日志：首次看到某个广播服务集合时记录，便于排查广播是否带 FF12/FFE1
        if let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID], !services.isEmpty {
            let key = services.map { $0.uuidString }.sorted().joined(separator: ",")
            if loggedAdServiceKeys.insert(key).inserted {
                log("广播服务 \(name): \(key)")
            }
        }
        let dev = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue, peripheral: peripheral)
        if let idx = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            // 避免高频刷新：名称未知或 RSSI 变化明显时才更新
            if discovered[idx].name == "未知设备" || abs(discovered[idx].rssi - RSSI.intValue) >= 4 {
                discovered[idx] = dev
                discovered.sort { ($0.isLikelyRadio ? 0 : 1, -$0.rssi) < ($1.isLikelyRadio ? 0 : 1, -$1.rssi) }
            }
        } else {
            discovered.append(dev)
            discovered.sort { ($0.isLikelyRadio ? 0 : 1, -$0.rssi) < ($1.isLikelyRadio ? 0 : 1, -$1.rssi) }
            log("发现设备 \(name)  RSSI \(RSSI.intValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isConnecting = false
        isConnected = true
        connectedName = peripheral.name ?? pendingConnectName
        pendingConnectName = nil
        statusState = .discoveringServices
        gattState = .discoveringServices
        peripheral.delegate = self
        peripheral.discoverServices(nil)
        log("已连接 \(peripheral.name ?? "设备") (MTU 由系统协商)")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isConnecting = false
        statusState = .connectFailed(error?.localizedDescription ?? L10n.s("error.unknown", "未知错误"))
        log("连接失败: \(error?.localizedDescription ?? "")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        cleanupConnection()
        statusState = .disconnected2
        connectedName = nil
        self.peripheral = nil
        log("连接已断开")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            log("发现服务失败: \(error.localizedDescription)")
            return
        }
        let services = peripheral.services ?? []
        let list = services.map { $0.uuid.uuidString }.joined(separator: ",")
        log("发现服务: \(list.isEmpty ? "无" : list)")
        gattState = .discoveringChars
        characteristicsExpected = services.count
        characteristicsReceived = 0
        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
        channelTask?.cancel()
        channelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, !Task.isCancelled, self.isConnected, !self.isReady else { return }
            self.log("GATT 未就绪: write=\(self.writeChar?.uuid.uuidString ?? "无") notify=\(self.notifyChars.map { $0.uuid.uuidString }) 服务=\(list)")
            self.gattState = .notReady
            self.statusState = .serviceNotFound
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            log("发现特征失败(\(service.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        let chars = service.characteristics ?? []
        let desc = chars.map { c -> String in
            var p: [String] = []
            if c.properties.contains(.read) { p.append("r") }
            if c.properties.contains(.write) { p.append("w") }
            if c.properties.contains(.writeWithoutResponse) { p.append("wn") }
            if c.properties.contains(.notify) { p.append("n") }
            if c.properties.contains(.indicate) { p.append("i") }
            return "\(c.uuid.uuidString)(\(p.joined(separator: "/")))"
        }.joined(separator: ", ")
        log("服务 \(service.uuid.uuidString) 特征: \(desc.isEmpty ? "无" : desc)")

        let sid = service.uuid.uuidString.uppercased()
        let canWrite: (CBCharacteristic) -> Bool = { $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse) }
        let canNotify: (CBCharacteristic) -> Bool = { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
        if sid == "FF12" {
            ff12Write = chars.first { $0.uuid == RadioManager.writeCharUUID && canWrite($0) }
            ff12Notify = chars.first { $0.uuid == RadioManager.notifyCharUUID && canNotify($0) }
        } else if sid.hasPrefix("5833FF01") {
            altWrite = chars.first { $0.uuid.uuidString.uppercased().hasPrefix("5833FF02") && canWrite($0) }
            altNotify = chars.first { $0.uuid.uuidString.uppercased().hasPrefix("5833FF03") && canNotify($0) }
        }
        // 与 Android `_subscribeAllNotifications` 一致：收集所有可通知/指示特征
        for c in chars where canNotify(c) {
            if !allNotifyChars.contains(where: { $0.uuid == c.uuid }) {
                allNotifyChars.append(c)
            }
        }
        characteristicsReceived += 1
        if characteristicsReceived >= max(1, characteristicsExpected) {
            startChannelSetup()
        }
    }

    /// 等全部服务/特征发现完成后，按 Android 官方 App 时序初始化：
    /// 写特征固定为 FF12 的 FFF2（不写只读的 FFF1），订阅全部 notify/indicate 特征（FFF3 + 5833FF03），
    /// 等待通知全部生效后再延迟 300ms 开放协议通道。
    private func startChannelSetup() {
        guard !channelSetupStarted else { return }
        channelSetupStarted = true
        readyScheduled = false
        notifiedUUIDs = []
        guard let w = ff12Write ?? altWrite else {
            gattState = .notReady
            return
        }
        writeChar = w
        activeChannel = (w == ff12Write) ? "FF12" : "5833"
        notifyChars = allNotifyChars
        if notifyChars.isEmpty {
            gattState = .notReady
            return
        }
        gattState = .subscribing(activeChannel)
        let names = notifyChars.map { "\($0.uuid.uuidString)(n=\($0.properties.contains(.notify)),i=\($0.properties.contains(.indicate)))" }.joined(separator: ",")
        log("选择写特征 \(activeChannel) \(w.uuid.uuidString)，订阅全部通知: \(names)")
        for n in notifyChars { peripheral?.setNotifyValue(true, for: n) }
        // 兜底：2s 内即使部分特征无状态回调也继续，避免卡死
        channelTask?.cancel()
        channelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.isConnected, !self.isReady else { return }
            self.log("通知状态回调超时（已确认 \(self.notifiedUUIDs.count)/\(self.notifyChars.count)），继续尝试握手")
            self.scheduleChannelReady(delay: 0)
        }
    }

    /// 仅切换写特征 FFF2 <-> 5833FF02，不改变通知订阅（保持全部通知开启）
    @discardableResult
    func switchChannel() -> Bool {
        guard isConnected else { return false }
        let useAlt = activeChannel != "5833"
        guard let w = useAlt ? altWrite : ff12Write else { return false }
        writeChar = w
        activeChannel = useAlt ? "5833" : "FF12"
        gattState = .ready(activeChannel)
        log("切换写特征 -> \(activeChannel) \(w.uuid.uuidString)（通知保持全订阅）")
        return true
    }

    private func scheduleChannelReady(delay: UInt64 = 300_000_000) {
        guard !readyScheduled, isConnected else { return }
        readyScheduled = true
        channelTask?.cancel()
        channelTask = nil
        Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard let self, self.isConnected, !self.isReady else { return }
            self.isReady = true
            self.statusState = .connected
            self.gattState = .ready(activeChannel)
            self.log("GATT 通道就绪（写 \(self.activeChannel)，已订阅 \(self.notifiedUUIDs.count)/\(self.notifyChars.count) 个通知特征）")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard notifyChars.contains(where: { $0.uuid == characteristic.uuid }) else { return }
        if let error {
            log("启用通知失败(\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        log("通知状态 \(characteristic.uuid.uuidString): notifying=\(characteristic.isNotifying)")
        if characteristic.isNotifying {
            notifiedUUIDs.insert(characteristic.uuid)
            if notifiedUUIDs.count >= notifyChars.count {
                scheduleChannelReady(delay: 300_000_000)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("收到数据错误: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        // FFF1 是只读特征，其 readValue 回调并非设备通知，不能作为探针命中依据
        if notifyChars.contains(where: { $0.uuid == characteristic.uuid }) {
            probeRXReceived = true
            handleIncoming([UInt8](data))
        } else {
            log("特征读回 \(characteristic.uuid.uuidString) \(data.count)B \(data.map { String(format: "%02X", $0) }.joined(separator: " "))")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == writeChar?.uuid else { return }
        guard let cont = writeContinuation else { return }
        writeContinuation = nil
        writeToken = nil
        if let error {
            log("写入失败: \(error.localizedDescription)")
            cont.resume(throwing: RadioError.writeFailed(error.localizedDescription))
        } else {
            cont.resume()
        }
    }
}
