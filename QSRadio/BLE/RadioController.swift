import Foundation
import Combine

/// 应用核心控制器：负责协议会话、参数读写、定位与 APRS 发送
final class RadioController: ObservableObject {
    let schema: RadioSchema
    let store: RadioStore
    let radio: RadioManager

    @Published var sessionInfo: K8ConnectionInfo?
    /// 握手请求中的随机 magicCode，后续 707/709 等命令须回传用于会话鉴权
    @Published var sessionMagic: UInt32?
    @Published var isBusy = false
    @Published var progress: Double = 0
    @Published var progressText = ""
    @Published var lastError: String?
    @Published var logs: [String] = []
    @Published var lastReadTime: Date?
    @Published var lastWriteTime: Date?
    /// 每个连接周期仅自动握手一次，失败后由用户手动重试，避免无限循环
    @Published var autoHandshakeTried = false

    init(schema: RadioSchema) {
        self.schema = schema
        self.store = RadioStore(schema: schema)
        self.radio = RadioManager()
        self.radio.onLog = { [weak self] line in
            self?.addLog(line)
        }
    }

    // MARK: 日志

    func addLog(_ line: String) {
        let formatter = Self.timeFormatter
        let entry = "[\(formatter.string(from: Date()))] \(line)"
        logs.append(entry)
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        print("[QSRadio][LOG] \(entry)")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func setProgress(_ p: Double, _ text: String) {
        progress = min(max(p, 0), 1)
        progressText = text
    }

    // MARK: 会话

    var isProtocolReady: Bool {
        radio.isConnected && radio.isReady && sessionInfo != nil
    }

    var canWrite: Bool {
        radio.isConnected && radio.isReady
    }

    /// 握手：发送 700，等待 701
    @discardableResult
    func handshake() async throws -> K8ConnectionInfo {
        guard radio.isConnected else { throw RadioError.notConnected }
        var lastError: Error = RadioError.timeout(K8MsgType.connectionResponse)
        // 先用已验证的默认参数直接握手（避免每次连接都等待探测）
        for attempt in 1...2 {
            if attempt > 1, radio.switchChannel() {
                addLog("已切换到备用 BLE 通道，重试握手")
                for _ in 0..<30 {
                    if radio.isReady { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            let magic = UInt32.random(in: 1...UInt32.max)
            let now: UInt32 = radio.activeProfile.timeMode == 0 ? UInt32(Date().timeIntervalSince1970) : 0
            let frame = K8Messages.connectionRequestFrame(magic: magic, time: now, flag8: radio.activeProfile.flagByte)
            addLog("发送握手请求 (700) 第\(attempt)次 magic=0x\(String(magic, radix: 16, uppercase: true)) time=\(now) flag8=\(radio.activeProfile.flagByte)")
            do {
                let resp = try await radio.request(expect: K8MsgType.connectionResponse, frame: frame, timeout: 3.0)
                let info = try K8Messages.parseConnectionResponse(resp)
                sessionInfo = info
                sessionMagic = magic
                addLog("握手成功，固件版本: \(info.versionString.isEmpty ? "未知" : info.versionString) magic=0x\(String(magic, radix: 16, uppercase: true))")
                return info
            } catch {
                lastError = error
                let isTimeout: Bool
                if case RadioError.timeout = error { isTimeout = true } else { isTimeout = false }
                addLog("握手第\(attempt)次失败: \(error.localizedDescription)")
                if !isTimeout { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        // 默认参数未通时启动全量传输探测，命中后用命中参数再试一次
        if let hit = await radio.probeTransport() {
            addLog("传输参数探测命中：\(hit)")
            let magic = UInt32.random(in: 1...UInt32.max)
            let now: UInt32 = radio.activeProfile.timeMode == 0 ? UInt32(Date().timeIntervalSince1970) : 0
            let frame = K8Messages.connectionRequestFrame(magic: magic, time: now, flag8: radio.activeProfile.flagByte)
            do {
                let resp = try await radio.request(expect: K8MsgType.connectionResponse, frame: frame, timeout: 3.0)
                let info = try K8Messages.parseConnectionResponse(resp)
                sessionInfo = info
                sessionMagic = magic
                addLog("探测后握手成功，固件版本: \(info.versionString.isEmpty ? "未知" : info.versionString)")
                return info
            } catch {
                lastError = error
                addLog("探测后握手仍失败: \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    /// 若未握手则自动握手
    func ensureSession() async throws {
        guard radio.isConnected, radio.isReady else { throw RadioError.notConnected }
        if sessionInfo == nil {
            _ = try await handshake()
        }
    }

    /// 处理设备断开后清理
    func resetSession() {
        sessionInfo = nil
        sessionMagic = nil
        autoHandshakeTried = false
    }

    // MARK: 读参数

    private static let chunkSize = 128

    /// 读取一个页（128 字节对齐）
    private func readPage(_ pageAddr: UInt32, expectedLength: Int) async throws {
        let len = min(RadioController.chunkSize, max(1, expectedLength))
        var lastError: Error?
        for attempt in 1...3 {
            do {
                let frame = K8Messages.readRequestFrame(address: pageAddr, length: UInt16(len), magic: sessionMagic ?? 0)
                let resp = try await radio.request(expect: K8MsgType.readResponse, frame: frame, timeout: 2.0)
                let result = try K8Messages.parseReadResponse(resp, expectedAddress: pageAddr)
                // 存整页（不足部分补 0）
                store.storePage(pageAddr, bytes: result.data)
                return
            } catch {
                lastError = error
                addLog("读取 0x\(String(pageAddr, radix: 16, uppercase: true)) 失败(第\(attempt)次): \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        throw lastError ?? RadioError.protocolError("读取失败")
    }

    /// 导入配置用：确保覆盖 addr 起始 length 字节的页已从对讲机读取（未连接/失败则放弃，走跳过逻辑）
    func ensurePagesLoaded(covering addr: UInt32, length: Int) async {
        let end = addr + UInt32(max(1, length))
        var page = RadioStore.align(addr)
        while page < end {
            if !store.isPageLoaded(page) {
                do {
                    try await ensureSession()
                    try await readPage(page, expectedLength: RadioController.chunkSize)
                } catch {
                    addLog("导入前补读 0x\(String(page, radix: 16, uppercase: true)) 失败: \(error.localizedDescription)")
                    return
                }
            }
            page += UInt32(RadioController.chunkSize)
        }
    }

    /// 先读取 0x11000 的信道启用标志区（999 字节，8 页），后续只读有效信道所在页
    func loadChannelFlags(force: Bool = false) async throws {
        guard let t = schema.table("channel_list"), let flag = t.flag else { return }
        if !force && store.channelFlagLoaded { return }
        let start = RadioStore.align(flag.addr)
        let end = flag.addr + UInt32(flag.length)
        var page = start
        while page < end {
            let len = min(RadioController.chunkSize, Int(end - page))
            if force || !store.isPageLoaded(page) {
                try await readPage(page, expectedLength: len)
            }
            page += UInt32(RadioController.chunkSize)
        }
        let count = t.maxCount ?? 0
        let used = (0..<count).filter { store.isChannelUsedByFlag($0) }
        addLog("信道标志已读取：有效 \(used.count)/\(count) 个，首信道=\(used.first.map { $0 + 1 } ?? 0)")
    }

    /// 读取连续区间（按 128 页对齐请求），visited 用于跨表页去重
    private func readRange(addr: UInt32, length: Int, force: Bool, progressBase: Double, progressSpan: Double, label: String, visited: inout Set<UInt32>) async throws {
        guard length > 0 else { return }
        let startPage = RadioStore.align(addr)
        let endPage = RadioStore.align(addr + UInt32(length - 1)) + UInt32(RadioStore.pageSize)
        let totalPages = Int((endPage - startPage) / UInt32(RadioStore.pageSize))
        var done = 0
        var page = startPage
        while page < endPage {
            if force || (!visited.contains(page) && !store.isPageLoaded(page)) {
                try await readPage(page, expectedLength: RadioStore.pageSize)
                visited.insert(page)
            }
            done += 1
            setProgress(progressBase + progressSpan * Double(done) / Double(max(1, totalPages)), "读取\(label)…")
            page += UInt32(RadioStore.pageSize)
        }
    }

    /// 读取单个表
    func readTable(_ key: String, force: Bool = true) async throws {
        guard let table = schema.table(key) else { return }
        if key == "channel_list" { try await loadChannelFlags(force: force) }
        let ranges = store.readRanges(for: table)
        guard !ranges.isEmpty else { return }
        let total = ranges.reduce(0) { $0 + max(1, Int((UInt32($1.length) + 127) / 128)) }
        var processed = 0
        let label = localizedTableName(table)
        var visited: Set<UInt32> = []
        for r in ranges {
            let pages = max(1, Int((UInt32(r.length) + 127) / 128))
            try await readRange(addr: r.addr, length: r.length, force: force,
                                progressBase: Double(processed) / Double(max(1, total)),
                                progressSpan: Double(pages) / Double(max(1, total)),
                                label: label, visited: &visited)
            processed += pages
        }
    }

    /// 读取全部参数表
    func readAll(force: Bool = true) async throws {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        let begin = Date()
        defer { isBusy = false; setProgress(0, "") }
        try await ensureSession()
        // 先取标志位，确保下面统计与读取只包含有效信道页
        try await loadChannelFlags(force: force)
        let keys = schema.rootKeys.filter { key in
            guard let t = schema.table(key) else { return false }
            return t.readAble && !store.readRanges(for: t).isEmpty
        }
        var tablesToRead: [(TableDef, [RadioStore.ReadRange])] = []
        var totalPages = 0
        for key in keys {
            guard let t = schema.table(key) else { continue }
            let ranges = store.readRanges(for: t)
            tablesToRead.append((t, ranges))
            for r in ranges {
                totalPages += max(1, Int((UInt32(r.length) + 127) / 128))
            }
        }
        var donePages = 0
        var visited: Set<UInt32> = []
        for (t, ranges) in tablesToRead {
            for r in ranges {
                let pages = max(1, Int((UInt32(r.length) + 127) / 128))
                try await readRange(addr: r.addr, length: r.length, force: force,
                                    progressBase: Double(donePages) / Double(max(1, totalPages)),
                                    progressSpan: Double(pages) / Double(max(1, totalPages)),
                                    label: localizedTableName(t), visited: &visited)
                donePages += pages
            }
        }
        lastReadTime = Date()
        store.dirtyPages.removeAll()
        addLog(String(format: "读取完成，共 %d 页，耗时 %.1f 秒", visited.count, Date().timeIntervalSince(begin)))
    }

    /// 确保某张表已加载
    func ensureTableLoaded(_ key: String) async throws {
        guard let table = schema.table(key) else { return }
        guard !isBusy else { return }
        // 未读 flag 时 readRanges 为全量，先只做快速判断；实际读取前再读 flag 缩小范围
        if store.readRanges(for: table).allSatisfy({ store.isRangeLoaded($0.addr, $0.length) }) {
            if key != "channel_list" || store.channelFlagLoaded { return }
        }
        isBusy = true
        lastError = nil
        let begin = Date()
        defer { isBusy = false; setProgress(0, "") }
        try await ensureSession()
        if key == "channel_list" { try await loadChannelFlags() }
        var visited: Set<UInt32> = []
        for r in store.readRanges(for: table) where !store.isRangeLoaded(r.addr, r.length) {
            try await readRange(addr: r.addr, length: r.length, force: false,
                                progressBase: 0, progressSpan: 1, label: localizedTableName(table), visited: &visited)
        }
        addLog(String(format: "已加载 %@，%d 页，耗时 %.1f 秒", key, visited.count, Date().timeIntervalSince(begin)))
        lastReadTime = Date()
    }

    // MARK: 写参数

    /// 写入所有脏页（每页 128 字节），带重试
    func writeDirty() async throws {
        guard !isBusy else { return }
        let pages = store.dirtyPages.sorted()
        guard !pages.isEmpty else {
            addLog("没有需要写入的修改")
            return
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false; setProgress(0, "") }
        try await ensureSession()
        var done = 0
        for page in pages {
            guard let data = store.pages[page] else { continue }
            try await writePage(page, data: data, progressBase: Double(done) / Double(pages.count), progressSpan: 1.0 / Double(pages.count))
            store.dirtyPages.remove(page)
            done += 1
        }
        lastWriteTime = Date()
        addLog("写入完成，共 \(pages.count) 页")
    }

    private func writePage(_ addr: UInt32, data: [UInt8], progressBase: Double, progressSpan: Double) async throws {
        var lastError: Error?
        for attempt in 1...10 {
            do {
                let frame = K8Messages.writeRequestFrame(address: addr, data: data, magic: sessionMagic ?? 0)
                let resp = try await radio.request(expect: K8MsgType.writeResponse, frame: frame, timeout: 2.0)
                let status = try K8Messages.parseWriteResponse(resp, expectedAddress: addr)
                if status != 0 && status != 0xFFFF {
                    addLog("写入 0x\(String(addr, radix: 16, uppercase: true)) 返回状态 \(status)")
                }
                setProgress(progressBase + progressSpan, String(format: "写入 0x%05X…", addr))
                return
            } catch {
                lastError = error
                addLog("写入 0x\(String(addr, radix: 16, uppercase: true)) 失败(第\(attempt)/10次): \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        throw lastError ?? RadioError.protocolError("写入失败")
    }

    /// 重启设备（type 1501），无响应
    func rebootDevice() async throws {
        guard radio.isConnected else { throw RadioError.notConnected }
        try await radio.sendFrame(K8Messages.rebootFrame())
        addLog("已发送重启指令 (1501)")
        sessionInfo = nil
    }

    // MARK: 定位同步

    /// 发送一次定位同步：把经纬度以 K8 固定 DMS 编码通过 700 帧上报
    func sendLocation(latitude: Double, longitude: Double) async throws {
        try await ensureSession()
        let latFixed = K8Aprs.fixedDMS(latitude)
        let lonFixed = K8Aprs.fixedDMS(longitude)
        let frame = K8Messages.locationReportFrame(latFixed: latFixed, lonFixed: lonFixed, time: UInt32(Date().timeIntervalSince1970))
        _ = try await radio.request(expect: K8MsgType.connectionResponse, frame: frame, timeout: 2.0)
    }

    /// 发送 AX.25/APRS 数据包（733 -> 734）
    func sendAprsPacket(_ packet: [UInt8]) async throws {
        try await ensureSession()
        guard packet.count <= 128 else { throw RadioError.protocolError("AX.25 数据包超过 128 字节") }
        let frame = K8Messages.aprsSendRequestFrame(packet: packet)
        let resp = try await radio.request(expect: K8MsgType.aprsSendResponse, frame: frame, timeout: 3.0)
        let result = try K8Messages.parseAprsSendResponse(resp)
        addLog("APRS 数据包已发送 (\(packet.count) 字节)，结果=\(result)")
    }

    // MARK: 配置辅助

    func localizedTableName(_ t: TableDef) -> String {
        if let k = t.localKey, let s = L10n.t(k) { return s }
        return t.name.isEmpty ? t.key : t.name
    }

    /// 从已读取的 APRS 基本设置中解析自身呼号、目标呼号与路径
    func aprsIdentity() -> (source: (call: String, ssid: UInt8), target: (call: String, ssid: UInt8), path: [(call: String, ssid: UInt8)]) {
        let table = schema.table("basic_settings")
        func bytes(_ key: String) -> [UInt8] {
            guard let t = table, let f = t.field(key: key),
                  let base = f.addr ?? t.addr, let b = store.readBytes(base + UInt32(f.offset), max(1, f.length)) else { return [] }
            return b
        }
        func intValue(_ key: String) -> Int {
            let b = bytes(key)
            var v = 0
            for (i, x) in b.enumerated() { v |= Int(x) << (8 * i) }
            return v
        }
        func strValue(_ key: String) -> String {
            ValueCodec.decodeASCII(bytes(key))
        }
        var call = strValue("self_callsign").trimmingCharacters(in: .whitespacesAndNewlines)
        if call.isEmpty { call = "NOCALL" }
        let ssid = UInt8(max(0, min(15, intValue("self_ssid"))))
        var targetCall = strValue("target_callsign").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetSsid = UInt8(max(0, min(15, intValue("target_ssid"))))
        if targetCall.isEmpty { targetCall = "APRS" }
        let pathStr = strValue("APRSPath")
        let path = K8Aprs.parsePath(pathStr)
        return ((call, ssid), (targetCall, targetSsid), path)
    }

    /// 信道是否有效：与 Android k8FlagRead 一致，低 4 位为 0xF 表示空信道
    func isChannelUsed(_ index: Int) -> Bool {
        store.isChannelUsedByFlag(index)
    }

    /// 按接收频率计算频段标志值（与 Android k8FlagWrite 一致；空/无效频率落入默认频段 1）
    func channelFlagValue(_ index: Int) -> UInt8 {
        guard let t = schema.table("channel_list") else { return 0xFF }
        var mhz: Double = 0
        if let base = t.itemBaseAddress(index: index),
           let f = t.field(key: "receiveFrequency"),
           let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)),
           case let .text(s) = v {
            mhz = Double(s) ?? 0
        }
        if mhz >= 470 { return 6 }
        else if mhz >= 400 { return 5 }
        else if mhz >= 350 { return 4 }
        else if mhz >= 174 { return 3 }
        else if mhz >= 136 { return 2 }
        else if mhz >= 108 { return 1 }
        else if mhz >= 50 && mhz <= 76 { return 0 }
        else { return 1 }
    }

    /// 按 Android k8FlagWrite 规则根据接收频率写入频段标志；空信道写 0xFF
    func setChannelUsed(_ index: Int, used: Bool) {
        guard let t = schema.table("channel_list"), let flag = t.flag else { return }
        let addr = flag.addr + UInt32(flag.offset + index)
        let value: UInt8 = used ? channelFlagValue(index) : 0xFF
        _ = store.writeBytes(addr, [value])
    }

    /// 按 schema 默认值初始化信道记录：64B 清零 + 各字段 defaultValue + 静噪 2。
    /// overwriteBasics=false 时保留现有名称与接收频率（用于修复未初始化的旧信道）。
    /// 背景固件把 0xFF 当有效值，未写入区域会显示 255 / 42949.67295 / 开关全开，故必须清零铺默认值。
    func initializeChannelDefaults(_ index: Int, overwriteBasics: Bool) {
        guard let t = schema.table("channel_list"), let base = channelBase(index) else { return }
        var keepName: FieldValue?
        var keepRxFreq: FieldValue?
        if !overwriteBasics {
            if let f = t.field(key: "name"), let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) { keepName = v }
            if let f = t.field(key: "receiveFrequency"), let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) { keepRxFreq = v }
        }
        _ = store.writeBytes(base, [UInt8](repeating: 0, count: RadioStore.pageSize))
        for f in t.recordFields() where f.type != .empty {
            guard let dv = f.defaultValue else { continue }
            let v: FieldValue
            if let b = dv as? Bool { v = .int(b ? 1 : 0) }
            else if let n = dv as? NSNumber { v = .int(n.intValue) }
            else if let i = dv as? Int { v = .int(i) }
            else if let s = dv as? String {
                v = (f.type == .string || f.type == .chinese) ? .text(s) : .int(Int(s) ?? 0)
            } else { continue }
            _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: v)
        }
        if let v = keepName, case let .text(s) = v, !s.isEmpty, let f = t.field(key: "name") {
            _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: v)
        }
        if let v = keepRxFreq, case let .text(s) = v, !s.isEmpty, let f = t.field(key: "receiveFrequency") {
            _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: v)
        }
        if overwriteBasics {
            if let f = t.field(key: "receiveFrequency") {
                _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: .text("430.00000"))
            }
            if let f = t.field(key: "name") {
                _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: .text(String(format: "CH%03d", index + 1)))
            }
        }
        // 用户约定：新增信道默认静噪 2
        if let f = t.field(key: "noiseFloor") {
            _ = store.setFieldValue(f, absoluteAddr: base + UInt32(f.offset), value: .int(2))
        }
    }

    /// 记录是否未初始化（带宽字节仍为 0xFF，说明从未铺过默认值）
    func isChannelUninitialized(_ index: Int) -> Bool {
        guard let t = schema.table("channel_list"), let base = channelBase(index) else { return false }
        if let f = t.field(key: "bandwidth"), let b = store.readBytes(base + UInt32(f.offset), 1)?.first, b != 0xFF { return false }
        return true
    }

    /// 按当前接收频率重算频段标志；与缓存不一致则写回缓存（点保存后写回设备）
    /// 用于修复标志频段与实际频率不符导致对讲机显示默认频率的问题
    func syncChannelFlag(_ index: Int) {
        guard isChannelUsed(index), let t = schema.table("channel_list"), let flag = t.flag else { return }
        let addr = flag.addr + UInt32(flag.offset + index)
        let target = channelFlagValue(index)
        if store.readBytes(addr, 1)?.first != target {
            _ = store.writeBytes(addr, [target])
            addLog("信道 \(index + 1) 频段标志已校正为 \(target)，点保存后写回")
        }
    }

    func channelBase(_ index: Int) -> UInt32? {
        schema.table("channel_list")?.itemBaseAddress(index: index)
    }

    /// 编辑未读取的空闲信道前，先补齐所在页，避免写回时覆盖同页其他信道
    func ensureChannelPageLoaded(_ index: Int) async {
        guard let base = channelBase(index), !store.isPageLoaded(RadioStore.align(base)),
              radio.isConnected, radio.isReady, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await ensureSession()
            try await readPage(RadioStore.align(base), expectedLength: RadioStore.pageSize)
        } catch {
            addLog("读取信道 \(index + 1) 所在页失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 信道删除与排序

    /// 删除信道：标志置空（低4位=0xF）+ 记录区写 0xFF，仅改缓存，保存后写回设备
    func deleteChannel(_ index: Int) {
        guard let t = schema.table("channel_list"), let flag = t.flag else { return }
        let flagAddr = flag.addr + UInt32(flag.offset + index)
        if let cur = store.readBytes(flagAddr, 1)?.first {
            _ = store.writeBytes(flagAddr, [(cur & 0xF0) | 0x0F])
        }
        if let base = t.itemBaseAddress(index: index), let size = t.byteSize {
            _ = store.writeBytes(base, [UInt8](repeating: 0xFF, count: size))
        }
        addLog("信道 \(index + 1) 已标记删除，点「写入」统一写回对讲机")
    }

    /// 拖动排序：按显示顺序重新分配信道内容（64B 记录 + 1B 频段标志一起搬）
    /// displayOrder 与界面 ForEach 的行序列一致；perm[k] 表示第 k 行应显示原先第几行的内容
    func moveChannels(displayOrder: [Int], fromOffsets: IndexSet, toOffset: Int) {
        guard let t = schema.table("channel_list"),
              let base = t.addr, let size = t.byteSize, let flag = t.flag else { return }
        var perm = Array(displayOrder.indices)
        perm.move(fromOffsets: fromOffsets, toOffset: toOffset)
        guard perm != Array(displayOrder.indices) else { return }
        // 先快照所有相关记录与标志，再统一写入，避免级联覆盖
        var records: [Int: [UInt8]] = [:]
        var flags: [Int: UInt8] = [:]
        for ch in displayOrder {
            if let rec = store.readBytes(base + UInt32(ch * size), size) { records[ch] = rec }
            if let f = store.readBytes(flag.addr + UInt32(flag.offset + ch), 1)?.first { flags[ch] = f }
        }
        var moved = 0
        for (k, dstCh) in displayOrder.enumerated() {
            let srcCh = displayOrder[perm[k]]
            guard srcCh != dstCh, let rec = records[srcCh] else { continue }
            _ = store.writeBytes(base + UInt32(dstCh * size), rec)
            if let f = flags[srcCh] {
                _ = store.writeBytes(flag.addr + UInt32(flag.offset + dstCh), [f])
            }
            moved += 1
        }
        if moved > 0 { addLog("信道已重新排序，点「写入」统一写回对讲机") }
    }
}
