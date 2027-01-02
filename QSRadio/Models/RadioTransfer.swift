import Foundation

// MARK: - 配置导入/导出（与泉盛安卓版 1.2.0(40) 的 JSON 文档骨架对齐）
// 安卓侧导出文档结构（逆向 DeviceTableCache._buildPersistDocument）：
// { deviceModel, schemaVersion: 2, savedAt: ISO8601,
//   payload: { deviceModel, tables: { <tableKey>: {type:"list",dataList:[行]} | {type:"buffer",bufferData:..} | {type:"values",values:{..}} } } }
// list 行为 {字段key: 值}；信道行额外带 band（频段标志字节）。

enum RadioTransfer {

    /// 导出当前缓存为 JSON（不与对讲机通信，只序列化已读取的数据）
    static func exportDocument(controller: RadioController) throws -> Data {
        let schema = controller.schema
        let store = controller.store
        var tables: [String: Any] = [:]

        for key in schema.rootKeys {
            guard let t = schema.table(key), t.readAble else { continue }

            if t.isList, let count = t.maxCount {
                var rows: [[String: Any]] = []
                for i in 0..<count {
                    // 只导出有效行（与安卓官方一致）；空行跳过
                    if let flag = t.flag,
                       let b = store.readBytes(flag.addr + UInt32(flag.offset + i), 1)?.first,
                       (Int(b) & 0x0F) == 0x0F {
                        continue
                    }
                    guard let base = t.itemBaseAddress(index: i) else { continue }
                    var row: [String: Any] = ["index": i]
                    for f in t.recordFields() {
                        guard let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) else { continue }
                        switch v {
                        case .int(let n): row[f.key] = n
                        case .text(let s): row[f.key] = s
                        }
                    }
                    if let flag = t.flag, let b = store.readBytes(flag.addr + UInt32(flag.offset + i), 1)?.first {
                        row["band"] = Int(b)
                    }
                    rows.append(row)
                }
                tables[key] = ["type": "list", "dataList": rows]
            } else {
                // 非列表表：按字段散点导出（group/object 型，字段带独立 addr）
                var values: [String: Any] = [:]
                for f in schema.table(key)?.editableFields(includeHidden: true) ?? [] {
                    guard let fbase = f.addr ?? t.addr else { continue }
                    guard let v = store.fieldValue(f, absoluteAddr: fbase + UInt32(f.offset)) else { continue }
                    switch v {
                    case .int(let n): values[f.key] = n
                    case .text(let s): values[f.key] = s
                    }
                }
                if !values.isEmpty {
                    tables[key] = ["type": "values", "values": values]
                }
            }
        }

        let now = ISO8601DateFormatter().string(from: Date())
        let doc: [String: Any] = [
            "deviceModel": schema.deviceModel,
            "schemaVersion": 2,
            "savedAt": now,
            "payload": [
                "deviceModel": schema.deviceModel,
                "tables": tables
            ]
        ]
        return try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
    }

    /// 把导入的 JSON 应用到本地缓存（不直接写对讲机）。
    /// 所在数据页未读取时会自动从对讲机补读（需已连接），失败才跳过。
    /// 返回 (应用的字段数, 补读失败跳过的字段数)
    static func importDocument(_ data: Data, into controller: RadioController) async throws -> (applied: Int, skipped: Int) {
        guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RadioError.protocolError(L10n.s("error.invalid_json", "文件不是有效的 JSON"))
        }
        let payload = (doc["payload"] as? [String: Any]) ?? doc
        guard let tables = payload["tables"] as? [String: Any] else {
            throw RadioError.protocolError(L10n.s("error.no_tables", "JSON 中缺少 tables 数据段"))
        }
        let schema = controller.schema
        let store = controller.store
        var applied = 0
        var skipped = 0

        // 净化非法值：0xFF（未初始化字节）落到开关/枚举上会被固件当有效值
        // （如 reverse_frequency=255 → 倒频开启 → 收发显示对调）
        func sanitize(_ f: FieldDef, _ n: Int) -> Int {
            if f.inputType == "toggle" { return n > 1 ? 0 : n }
            if f.inputType == "picker", let key = f.optionKey {
                let opts = schema.enumOptions(for: key)
                if !opts.isEmpty && !opts.contains(where: { $0.id == n }) {
                    if let d = (f.defaultValue as? NSNumber)?.intValue, opts.contains(where: { $0.id == d }) {
                        return d
                    }
                    return opts.contains(where: { $0.id == 0 }) ? 0 : opts[0].id
                }
            }
            return n
        }

        func applyValue(_ f: FieldDef, addr: UInt32, value: Any) async -> Bool {
            // 所在页未加载 → 先从对讲机补读（ deleted 信道所在的页通常没读过）
            if !store.isRangeLoaded(addr, Int(f.length)) {
                await controller.ensurePagesLoaded(covering: addr, length: max(1, f.length))
            }
            let fv: FieldValue
            if let n = value as? Int { fv = .int(sanitize(f, n)) }
            else if let b = value as? Bool { fv = .int(b ? 1 : 0) }
            else if let s = value as? String {
                if f.type == .string || f.type == .chinese || f.isFrequency {
                    fv = .text(s)
                } else if let d = Double(s), d == d.rounded() {
                    fv = .int(sanitize(f, Int(d)))
                } else {
                    fv = .text(s)
                }
            } else { return false }
            return store.setFieldValue(f, absoluteAddr: addr, value: fv)
        }

        for (key, raw) in tables {
            guard let t = schema.table(key), let entry = raw as? [String: Any] else { continue }

            if let rows = entry["dataList"] as? [[String: Any]] {
                let count = t.maxCount ?? rows.count
                // 兼容安卓官方导出：dataList 只含有效行且带 index/relativeIndex 字段，
                // 优先用行内索引定位，避免按数组位置对齐错位
                func resolveIndex(_ row: [String: Any], _ pos: Int) -> Int? {
                    if let n = row["index"] as? Int { return n }
                    if let r = row["relativeIndex"] as? Int { return r - 1 }
                    if let id = row["id"] as? Int { return id - 1 }
                    return pos
                }
                // 无 band 字段时按接收频率推算频段标志（安卓官方导出不含 band）
                func bandFromFrequency(_ row: [String: Any]) -> Int? {
                    guard let s = row["receiveFrequency"] as? String, let mhz = Double(s), mhz > 0 else { return nil }
                    if mhz >= 470 { return 6 }
                    if mhz >= 400 { return 5 }
                    if mhz >= 350 { return 4 }
                    if mhz >= 174 { return 3 }
                    if mhz >= 136 { return 2 }
                    if mhz >= 108 { return 1 }
                    if mhz >= 50 && mhz <= 76 { return 0 }
                    return 1
                }
                func writeFlag(_ slot: Int, _ byte: Int) async -> Bool {
                    guard let flag = t.flag else { return false }
                    let faddr = flag.addr + UInt32(flag.offset + slot)
                    if !store.isRangeLoaded(faddr, 1) {
                        await controller.ensurePagesLoaded(covering: faddr, length: 1)
                    }
                    return store.writeBytes(faddr, [UInt8(truncatingIfNeeded: byte)])
                }
                for (i, row) in rows.enumerated() where !row.isEmpty {
                    guard let slot = resolveIndex(row, i), slot >= 0, slot < count,
                          let base = t.itemBaseAddress(index: slot) else { continue }
                    // 空信道：只写频段标志，跳过记录区（0xFF 垃圾值无意义，还能少写几十页）
                    let bandVal = (row["band"] as? Int) ?? -1
                    if bandVal >= 0 && (bandVal & 0x0F) == 0x0F {
                        if await writeFlag(slot, bandVal) { applied += 1 } else { skipped += 1 }
                        continue
                    }
                    // 有效行：写记录前先把频段标志就位（有 band 用 band，否则按频率推算）
                    if bandVal >= 0 {
                        if await writeFlag(slot, bandVal) { applied += 1 }
                    } else if let computed = bandFromFrequency(row) {
                        if await writeFlag(slot, computed) { applied += 1 }
                    }
                    for (k, v) in row {
                        guard k != "band" else { continue }
                        if v is NSNull { continue }
                        guard let f = t.field(key: k) else { continue }
                        if await applyValue(f, addr: base + UInt32(f.offset), value: v) { applied += 1 } else { skipped += 1 }
                    }
                }
            } else if let values = entry["values"] as? [String: Any] {
                for (k, v) in values {
                    if v is NSNull { continue }
                    guard let f = t.field(key: k), let fbase = f.addr ?? t.addr else { continue }
                    if await applyValue(f, addr: fbase + UInt32(f.offset), value: v) { applied += 1 } else { skipped += 1 }
                }
            } else if let buf = entry["bufferData"] as? [Int], let addr = t.addr {
                let bytes = buf.map { UInt8(clamping: $0) }
                var a = addr, idx = 0
                while idx < bytes.count {
                    let n = min(RadioStore.pageSize, bytes.count - idx)
                    if !store.isRangeLoaded(a, n) {
                        await controller.ensurePagesLoaded(covering: a, length: n)
                    }
                    if store.writeBytes(a, Array(bytes[idx..<idx + n])) { applied += n } else { skipped += n }
                    a += UInt32(n); idx += n
                }
            }
        }
        return (applied, skipped)
    }

    // MARK: 整机镜像（.dat/.qs，与安卓官方备份格式互通：文件偏移 = 设备地址）

    /// 可写表覆盖的页集合（镜像恢复只对这些页标脏写回）
    static func writablePages(schema: RadioSchema) -> Set<UInt32> {
        var pages: Set<UInt32> = []
        func cover(_ addr: UInt32, _ length: Int) {
            guard length > 0 else { return }
            let end = addr + UInt32(length - 1)
            var p = RadioStore.align(addr)
            while p <= end {
                pages.insert(p)
                p += UInt32(RadioStore.pageSize)
            }
        }
        func walkFields(_ fs: [FieldDef]) {
            for f in fs {
                if let a = f.addr, f.type != .empty, f.type != .unknown {
                    cover(RadioStore.align(a + UInt32(max(0, f.offset))), max(1, f.length))
                }
                walkFields(f.children)
            }
        }
        for key in schema.rootKeys {
            guard let t = schema.table(key), t.writeAble else { continue }
            if t.isList, let base = t.addr, let size = t.byteSize, let count = t.maxCount {
                cover(base, size * count)
                if let flag = t.flag { cover(flag.addr, flag.length) }
            } else if t.type != "group", let base = t.addr, let size = t.byteSize {
                cover(base, size)
            } else if t.type == "group" {
                walkFields(t.fields)
            }
        }
        return pages
    }

    /// 导出整机镜像（缓存序列化，未读区域填 0x00，与安卓官方一致）
    static func exportQsImage(controller: RadioController) -> Data {
        let store = controller.store
        let span = store.imageSpan()
        return store.exportImage(span: span > 0 ? span : 0x45408)
    }

    /// 导入整机镜像到缓存。返回 (标脏页数, 镜像大小)
    static func importQsImage(_ data: Data, into controller: RadioController) -> (dirty: Int, span: Int) {
        let store = controller.store
        let span = store.imageSpan()
        var image = data
        if image.count > span {
            image = image.prefix(span)
        }
        let writable = writablePages(schema: controller.schema)
        let dirty = store.restoreFromImage(image, writablePages: writable)
        return (dirty, span)
    }
}
