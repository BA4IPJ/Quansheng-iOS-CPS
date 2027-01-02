import Foundation
import Combine

// MARK: - 字段值编解码

enum FieldValue: Equatable {
    case int(Int)
    case text(String)
}

enum ValueCodec {

    /// GB2312 编码。部分系统未注册 GB_2312_80，此时使用其超集 GB18030 / GBK（GB2312 汉字字节完全一致）
    static let gb2312: String.Encoding = {
        let base = CFStringEncoding(CFStringEncodings.GB_2312_80.rawValue)
        if CFStringIsEncodingAvailable(base) {
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(base))
        }
        let gb18030 = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        if CFStringIsEncodingAvailable(gb18030) {
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gb18030))
        }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GBK_95.rawValue)))
    }()

    static func trimNul(_ bytes: [UInt8]) -> [UInt8] {
        if let idx = bytes.firstIndex(of: 0) { return Array(bytes[..<idx]) }
        return bytes
    }

    static func decodeGB2312(_ bytes: [UInt8]) -> String {
        let raw = trimNul(bytes)
        if let s = String(bytes: raw, encoding: gb2312) { return s }
        return String(bytes: raw, encoding: .isoLatin1) ?? ""
    }

    /// GB2312 编码并按最大字节数截断（不切断双字节字符），不足补 0
    static func encodeGB2312(_ text: String, length: Int) -> [UInt8] {
        var out: [UInt8] = []
        for ch in text {
            let s = String(ch)
            guard let data = s.data(using: gb2312) ?? s.data(using: .ascii) else { continue }
            if out.count + data.count > length { break }
            out.append(contentsOf: data)
        }
        if out.count < length { out.append(contentsOf: [UInt8](repeating: 0, count: length - out.count)) }
        return out
    }

    static func decodeASCII(_ bytes: [UInt8]) -> String {
        let raw = trimNul(bytes)
        return String(bytes: raw, encoding: .ascii) ?? String(bytes: raw, encoding: .isoLatin1) ?? ""
    }

    static func encodeASCII(_ text: String, length: Int) -> [UInt8] {
        var out: [UInt8] = []
        for b in text.utf8 where b < 0x80 {
            if out.count >= length { break }
            out.append(b)
        }
        if out.count < length { out.append(contentsOf: [UInt8](repeating: 0, count: length - out.count)) }
        return out
    }

    static func formatFrequency(_ mhz: Double) -> String {
        let s = String(format: "%.5f", mhz)
        var trimmed = s
        while trimmed.hasSuffix("0") && trimmed.count > 7 { trimmed.removeLast() } // 至少保留 3 位小数
        return trimmed
    }

    static func parseFrequency(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        return Double(cleaned)
    }

    /// 解码字段值
    static func decode(_ f: FieldDef, bytes: [UInt8]) -> FieldValue {
        let len = max(1, min(f.length, bytes.count))
        let slice = Array(bytes.prefix(len))

        if f.isFrequency {
            let raw = slice.u32LE(0)
            return .text(formatFrequency(Double(raw) / 100000.0))
        }
        switch f.type {
        case .chinese:
            return .text(decodeGB2312(slice))
        case .string:
            if f.inputType == "picker" || f.inputType == "toggle" {
                return .int(Int(slice.first ?? 0))
            }
            return .text(decodeASCII(slice))
        default:
            break
        }
        // int / bool
        var value = 0
        for (i, b) in slice.enumerated() { value |= Int(b) << (8 * i) }
        return .int(value)
    }

    /// 编码字段值到字节数组（长度 = max(f.length, 1)），返回新字节
    static func encode(_ f: FieldDef, value: FieldValue) -> [UInt8] {
        let len = max(1, f.length)
        switch value {
        case let .text(text):
            if f.isFrequency {
                let mhz = parseFrequency(text) ?? 0
                let raw = UInt32(max(0, (mhz * 100000.0).rounded()))
                var out = [UInt8](repeating: 0, count: 4)
                out.putU32LE(raw, at: 0)
                return out.count >= len ? Array(out.prefix(len)) : out
            }
            if f.isGb2312 {
                return encodeGB2312(text, length: len)
            }
            return encodeASCII(text, length: len)
        case let .int(v):
            var out = [UInt8](repeating: 0, count: len)
            var n = v
            if f.inputType == "toggle" { n = v != 0 ? 1 : 0 }
            for i in 0..<len {
                out[i] = UInt8(truncatingIfNeeded: n >> (8 * i))
            }
            return out
        }
    }

    static func describe(_ f: FieldDef, value: FieldValue) -> String {
        switch value {
        case let .int(v):
            if f.inputType == "toggle" { return v != 0 ? "ON" : "OFF" }
            return "\(v)"
        case let .text(t):
            return t.isEmpty ? "—" : t
        }
    }
}

// MARK: - 参数存储（按 128 字节分页缓存）

final class RadioStore: ObservableObject {
    static let pageSize = 128

    let schema: RadioSchema
    /// key = 向下对齐到 128 的页起始地址；value 固定 128 字节
    @Published var pages: [UInt32: [UInt8]] = [:]
    @Published var dirtyPages: Set<UInt32> = []
    @Published var revision: Int = 0   // 每次变更 +1，用于刷新 SwiftUI

    init(schema: RadioSchema) {
        self.schema = schema
    }

    static func align(_ addr: UInt32) -> UInt32 { (addr / UInt32(pageSize)) * UInt32(pageSize) }

    var dirtyCount: Int { dirtyPages.count }

    func isPageLoaded(_ page: UInt32) -> Bool { pages[page] != nil }

    func isRangeLoaded(_ addr: UInt32, _ length: Int) -> Bool {
        guard length > 0 else { return true }
        var cur = addr
        let end = addr + UInt32(length)
        while cur < end {
            let page = RadioStore.align(cur)
            if pages[page] == nil { return false }
            let next = max(cur + 1, page + UInt32(RadioStore.pageSize))
            cur = next
        }
        return true
    }

    func readBytes(_ addr: UInt32, _ length: Int) -> [UInt8]? {
        guard length > 0 else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(length)
        var cur = addr
        let end = addr + UInt32(length)
        while cur < end {
            let page = RadioStore.align(cur)
            guard let buf = pages[page] else { return nil }
            let offset = Int(cur - page)
            let take = min(RadioStore.pageSize - offset, Int(end - cur))
            out.append(contentsOf: buf[offset..<(offset + take)])
            cur += UInt32(take)
        }
        return out
    }

    /// 仅写入已加载页；要求目标页已存在
    @discardableResult
    func writeBytes(_ addr: UInt32, _ bytes: [UInt8], markDirty: Bool = true) -> Bool {
        guard !bytes.isEmpty else { return true }
        // 检查所有页都已加载
        let end = addr + UInt32(bytes.count)
        var cur = addr
        while cur < end {
            let page = RadioStore.align(cur)
            if pages[page] == nil { return false }
            cur = max(cur + 1, page + UInt32(RadioStore.pageSize))
        }
        var idx = 0
        cur = addr
        while cur < end {
            let page = RadioStore.align(cur)
            let offset = Int(cur - page)
            let take = min(RadioStore.pageSize - offset, Int(end - cur))
            pages[page]![offset..<(offset + take)] = bytes[idx..<(idx + take)]
            if markDirty { dirtyPages.insert(page) }
            idx += take
            cur += UInt32(take)
        }
        revision &+= 1
        objectWillChange.send()
        return true
    }

    /// 把从设备读到的页数据存入缓存
    func storePage(_ page: UInt32, bytes: [UInt8]) {
        var buf = [UInt8](repeating: 0, count: RadioStore.pageSize)
        for (i, b) in bytes.enumerated() where i < RadioStore.pageSize { buf[i] = b }
        pages[page] = buf
        dirtyPages.remove(page)
        revision &+= 1
    }

    func clearAll() {
        pages.removeAll()
        dirtyPages.removeAll()
        revision &+= 1
    }

    func markAllDirty() {
        dirtyPages = Set(pages.keys)
        revision &+= 1
    }

    // MARK: 整机镜像（.dat/.qs，文件偏移 = 设备地址，与安卓官方导出一致）

    /// schema 覆盖的镜像总大小（所有表/字段的最大结束地址）
    func imageSpan() -> Int {
        var maxEnd = 0
        func eat(_ f: FieldDef) {
            if let a = f.addr, f.type != .unknown {
                let end = Int(a) + max(0, f.offset) + max(1, f.length)
                maxEnd = max(maxEnd, end)
            }
            for c in f.children { eat(c) }
        }
        for key in schema.rootKeys {
            guard let t = schema.table(key) else { continue }
            if t.isList, let base = t.addr, let size = t.byteSize, let count = t.maxCount {
                maxEnd = max(maxEnd, Int(base) + size * count)
                if let flag = t.flag {
                    maxEnd = max(maxEnd, Int(flag.addr) + flag.offset + max(flag.length, count))
                }
            } else if t.type != "group", let base = t.addr, let size = t.byteSize {
                maxEnd = max(maxEnd, Int(base) + size)
            }
            for f in t.fields { eat(f) }
        }
        return maxEnd
    }

    /// 整机镜像恢复缓存：已加载页仅在内容不同时标脏；未加载页直接用镜像建页。
    /// writablePages 中页才允许标脏（真正写回设备）。返回标脏页数。
    @discardableResult
    func restoreFromImage(_ image: Data, writablePages: Set<UInt32>) -> Int {
        let count = image.count
        var dirty = 0
        var off = 0
        while off < count {
            let page = UInt32(off)
            let take = min(RadioStore.pageSize, count - off)
            let img = [UInt8](image[off..<off + take])
            let writable = writablePages.contains(page)
            if var buf = pages[page] {
                let changed = zip(buf.prefix(take), img).contains { $0 != $1 }
                if changed {
                    buf.replaceSubrange(0..<take, with: img)
                    pages[page] = buf
                    if writable { dirtyPages.insert(page); dirty += 1 }
                    revision &+= 1
                }
            } else {
                var buf = [UInt8](repeating: 0, count: RadioStore.pageSize)
                buf.replaceSubrange(0..<take, with: img)
                pages[page] = buf
                if writable { dirtyPages.insert(page); dirty += 1 }
                revision &+= 1
            }
            off += take
        }
        objectWillChange.send()
        return dirty
    }

    /// 把缓存序列化为整机镜像（未加载区域填 0x00，与安卓官方行为一致）
    func exportImage(span: Int) -> Data {
        var image = [UInt8](repeating: 0, count: max(0, span))
        for (page, buf) in pages {
            let off = Int(page)
            guard off >= 0, off < image.count else { continue }
            let take = min(RadioStore.pageSize, image.count - off)
            image.replaceSubrange(off..<(off + take), with: buf.prefix(take))
        }
        return Data(image)
    }

    // MARK: 字段读写

    func fieldValue(_ f: FieldDef, base: UInt32) -> FieldValue? {
        guard let addr = f.addr ?? Optional(base) else { return nil }
        return fieldValue(f, absoluteAddr: addr)
    }

    func fieldValue(_ f: FieldDef, absoluteAddr: UInt32) -> FieldValue? {
        let len = max(1, f.length)
        guard let bytes = readBytes(absoluteAddr, len) else { return nil }
        return ValueCodec.decode(f, bytes: bytes)
    }

    @discardableResult
    func setFieldValue(_ f: FieldDef, absoluteAddr: UInt32, value: FieldValue) -> Bool {
        let bytes = ValueCodec.encode(f, value: value)
        return writeBytes(absoluteAddr, bytes)
    }

    // MARK: relatedFields 联动（亚音类型 ↔ 亚音数值等）

    /// 字段在表内（可含列表项基址）的绝对地址，与各视图的取址逻辑一致
    func fieldAddress(of f: FieldDef, table: TableDef, base: UInt32?) -> UInt32? {
        if let a = f.addr { return a + UInt32(f.offset) }
        if let b = base { return b + UInt32(f.offset) }
        if let a = table.addr, !(table.type == "group" && a == 0) { return a + UInt32(f.offset) }
        return nil
    }

    /// 依据同表中类型字段（带 relatedFields）的当前值，返回字段的生效选项表
    func effectiveOptionKey(for field: FieldDef, table: TableDef, base: UInt32?) -> String? {
        for t in table.fields where !t.relatedFields.isEmpty {
            guard let addr = fieldAddress(of: t, table: table, base: base),
                  let v = fieldValue(t, absoluteAddr: addr),
                  case let .int(tv) = v,
                  let rules = t.relatedFields[tv],
                  let rule = rules[field.key],
                  let ok = rule.optionKey else { continue }
            if ok != field.optionKey { return ok }
        }
        return nil
    }

    /// 类型字段被修改后，按 relatedFields 规则写入关联字段的默认值（如选模拟亚音后数值置 630）
    @discardableResult
    func applyRelatedFields(of field: FieldDef, newValue: Int, table: TableDef, base: UInt32?) -> Bool {
        guard let rules = field.relatedFields[newValue], !rules.isEmpty else { return false }
        var changed = false
        for (key, rule) in rules {
            guard let target = table.field(key: key),
                  let addr = fieldAddress(of: target, table: table, base: base) else { continue }
            if let v = rule.value {
                changed = setFieldValue(target, absoluteAddr: addr, value: .int(v)) || changed
            }
        }
        return changed
    }

    // MARK: 表的读取范围

    struct ReadRange {
        let addr: UInt32
        let length: Int
    }

    /// 信道 flag 区是否已加载
    var channelFlagLoaded: Bool {
        guard let t = schema.table("channel_list"), let flag = t.flag else { return false }
        return isRangeLoaded(flag.addr, flag.length)
    }

    /// Android k8FlagRead：低 4 位为 0xF 表示空信道，其余（0~6 频段）表示有效
    func isChannelUsedByFlag(_ index: Int) -> Bool {
        guard let t = schema.table("channel_list"), let flag = t.flag else { return true }
        let addr = flag.addr + UInt32(flag.offset + index)
        guard let b = readBytes(addr, 1)?.first else { return true }
        return (b & 0x0F) != 0x0F
    }

    /// 根据已加载的 flag 合并出有效信道占用的 128 字节页区间（跳过整段空闲区）
    private func activeChannelRanges(_ table: TableDef, base: UInt32, size: Int, count: Int) -> [ReadRange] {
        var pages: Set<UInt32> = []
        for i in 0..<count where isChannelUsedByFlag(i) {
            let start = base + UInt32(i * size)
            let end = start + UInt32(max(1, size))
            var page = RadioStore.align(start)
            while page < end {
                pages.insert(page)
                page += UInt32(RadioStore.pageSize)
            }
        }
        // 未识别到有效信道时回退为全量，避免误判导致界面空白
        if pages.isEmpty {
            return [ReadRange(addr: base, length: size * count)]
        }
        let sorted = pages.sorted()
        var ranges: [ReadRange] = []
        var runStart = sorted[0]
        var runEnd = runStart + UInt32(RadioStore.pageSize)
        for page in sorted.dropFirst() {
            if page == runEnd {
                runEnd += UInt32(RadioStore.pageSize)
            } else {
                ranges.append(ReadRange(addr: runStart, length: Int(runEnd - runStart)))
                runStart = page
                runEnd = page + UInt32(RadioStore.pageSize)
            }
        }
        ranges.append(ReadRange(addr: runStart, length: Int(runEnd - runStart)))
        return ranges
    }

    /// 计算表需要从设备读取的地址区间
    func readRanges(for table: TableDef) -> [ReadRange] {
        var ranges: [ReadRange] = []
        if table.isList, let base = table.addr, let size = table.byteSize, let count = table.maxCount {
            if table.key == "channel_list", channelFlagLoaded {
                ranges.append(contentsOf: activeChannelRanges(table, base: base, size: size, count: count))
            } else {
                ranges.append(ReadRange(addr: base, length: size * count))
            }
            if let flag = table.flag {
                ranges.append(ReadRange(addr: flag.addr, length: flag.length))
            }
            return ranges
        }
        if table.type == "group" {
            var spans: [UInt32: (Int, Int)] = [:] // addr -> (minOffset, maxEnd)
            func walk(_ fs: [FieldDef]) {
                for f in fs {
                    if let a = f.addr, f.type != .empty, f.type != .unknown {
                        let len = max(1, f.length)
                        if let cur = spans[a] {
                            spans[a] = (min(cur.0, f.offset), max(cur.1, f.offset + len))
                        } else {
                            spans[a] = (f.offset, f.offset + len)
                        }
                    }
                    if !f.children.isEmpty { walk(f.children) }
                }
            }
            walk(table.fields)
            for (addr, span) in spans.sorted(by: { $0.key < $1.key }) {
                let start = addr + UInt32(max(0, span.0))
                let end = addr + UInt32(max(span.1, span.0 + 1))
                if end > start {
                    ranges.append(ReadRange(addr: start, length: Int(end - start)))
                }
            }
            return ranges
        }
        if table.type == "band", let base = table.addr {
            let size = table.byteSize ?? (table.fields.first?.length ?? 0)
            if size > 0 {
                ranges.append(ReadRange(addr: base, length: size))
            }
        }
        return ranges
    }
}
