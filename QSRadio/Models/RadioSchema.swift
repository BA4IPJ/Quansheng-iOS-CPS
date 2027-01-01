import Foundation

// MARK: - 字段定义

enum FieldKind: String {
    case int, bool, string, chinese, empty, buffer, list, unknown
}

/// relatedFields 单条规则：当类型字段取某值时，关联字段应使用的选项表/默认值
struct RelatedFieldRule {
    let value: Int?
    let optionKey: String?
    let editable: Bool?
}

struct EnumOption: Identifiable, Hashable {
    let id: Int
    let name: String
    let localKey: String?
}

struct FieldDef: Identifiable {
    let id: String
    let name: String
    let key: String
    let localKey: String?
    let type: FieldKind
    let inputType: String?
    let length: Int
    let addr: UInt32?
    let offset: Int
    let defaultValue: Any?
    let optionKey: String?
    let relatedFields: [Int: [String: RelatedFieldRule]]
    let valueReadFormat: String?
    let valueWriteFormat: String?
    let maxLength: Int?
    let helperText: String?
    let hidden: Bool
    let editable: Bool
    let isStatic: Bool
    let children: [FieldDef]

    /// 是否可以在通用表单中编辑
    var isEditable: Bool {
        guard !hidden, !isStatic, editable else { return false }
        guard type != .empty, type != .buffer, type != .list, type != .unknown else { return false }
        if let f = valueReadFormat {
            switch f {
            case "k8Gb2312NameRead", "k8FrequencyRead", "asciiValueRead": break
            default: return false
            }
        }
        return true
    }

    /// 是否是带自定义值格式的频率字段
    var isFrequency: Bool { valueReadFormat == "k8FrequencyRead" || valueWriteFormat == "k8FrequencyWrite" }
    var isGb2312: Bool { valueReadFormat == "k8Gb2312NameRead" || type == .chinese }
}

struct FlagDef {
    let addr: UInt32
    let length: Int
    let offset: Int
}

struct TableDef: Identifiable {
    var id: String { key }
    let key: String
    let name: String
    let localKey: String?
    let type: String              // group / list / band / object
    let addr: UInt32?
    let offset: Int
    let byteSize: Int?
    let maxCount: Int?
    let fields: [FieldDef]
    let flag: FlagDef?
    let listFields: [String]
    let readAble: Bool
    let writeAble: Bool
    let hiddenBy: String?
    let staticNames: [String]

    var isList: Bool { type == "list" }

    /// 可编辑字段（递归展开子字段，排除按钮/隐藏/不支持格式）
    func editableFields(includeHidden: Bool = false) -> [FieldDef] {
        var out: [FieldDef] = []
        func walk(_ fs: [FieldDef]) {
            for f in fs {
                if includeHidden {
                    if f.type != .empty && f.type != .buffer && f.type != .list && f.type != .unknown {
                        out.append(f)
                    }
                } else if f.isEditable {
                    out.append(f)
                }
                if !f.children.isEmpty { walk(f.children) }
            }
        }
        walk(fields)
        return out
    }

    /// 记录编辑用：包含 hidden 的字段（如信道的接收频率），排除特殊控件与暂不支持的格式
    func recordFields() -> [FieldDef] {
        fields.filter { f in
            guard f.type != .empty, f.type != .unknown, f.type != .buffer, f.type != .list else { return false }
            if f.isStatic { return false }
            if let rf = f.valueReadFormat,
               !["k8Gb2312NameRead", "k8FrequencyRead", "asciiValueRead"].contains(rf) {
                return false
            }
            return f.length > 0
        }
    }

    func field(key: String) -> FieldDef? {
        var found: FieldDef?
        func walk(_ fs: [FieldDef]) {
            for f in fs {
                if f.key == key { found = f }
                if !f.children.isEmpty { walk(f.children) }
            }
        }
        walk(fields)
        return found
    }

    /// 列表项在内存中的地址
    func itemBaseAddress(index: Int) -> UInt32? {
        guard let base = addr, let size = byteSize else { return nil }
        return base + UInt32(index * size)
    }

    /// 字段在给定基址上的绝对地址
    func absoluteAddress(of field: FieldDef, itemBase: UInt32? = nil) -> UInt32? {
        if let a = field.addr { return a }
        if let b = itemBase { return b + UInt32(field.offset) }
        if let a = addr, type != "group" { return a + UInt32(field.offset) }
        return nil
    }
}

struct TableGroupDef: Identifiable {
    var id: String { localKey ?? name }
    let name: String
    let localKey: String?
    let tables: [String]
}

struct TabDef: Identifiable {
    var id: String { tableKey ?? localKey ?? name }
    let name: String
    let localKey: String?
    let type: String       // table / group
    let tableKey: String?
    let groups: [TableGroupDef]
}

// MARK: - 机型 Schema

final class RadioSchema {
    let deviceModel: String
    let tabs: [TabDef]
    let groups: [TableGroupDef]
    let enums: [String: [EnumOption]]
    let tables: [String: TableDef]
    let rootKeys: [String]

    init(empty: Bool) {
        deviceModel = "K8"
        tabs = []
        groups = []
        enums = [:]
        tables = [:]
        rootKeys = []
    }

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        deviceModel = obj["deviceModel"] as? String ?? "K8"

        // 枚举
        var enumsOut: [String: [EnumOption]] = [:]
        if let rawEnums = obj["enums"] as? [String: Any] {
            for (key, value) in rawEnums {
                guard let list = value as? [[String: Any]] else { continue }
                var options: [EnumOption] = []
                for (i, item) in list.enumerated() {
                    // 枚举条目若带真实存储值（如 CTCSS 630=63.0Hz、scan_list 255=无），以 value 为 id
                    var id = i
                    if let v = item["value"] as? NSNumber {
                        id = v.intValue
                    } else if let s = item["value"] as? String, let n = Int(s) {
                        id = n
                    }
                    options.append(EnumOption(id: id,
                                              name: item["name"] as? String ?? "\(i)",
                                              localKey: item["localKey"] as? String))
                }
                enumsOut[key] = options
            }
        }
        enums = enumsOut

        // 表
        var tablesOut: [String: TableDef] = [:]
        if let rawTables = obj["table"] as? [String: Any] {
            for (key, value) in rawTables {
                guard let dict = value as? [String: Any] else { continue }
                tablesOut[key] = RadioSchema.parseTable(key: key, dict: dict)
            }
        }
        tables = tablesOut
        rootKeys = obj["root"] as? [String] ?? []

        // tabs
        var tabsOut: [TabDef] = []
        if let rawTabs = obj["tabs"] as? [[String: Any]] {
            for t in rawTabs {
                let type = t["type"] as? String ?? "table"
                var groups: [TableGroupDef] = []
                if let rawGroups = t["groups"] as? [[String: Any]] {
                    for g in rawGroups {
                        groups.append(TableGroupDef(name: g["name"] as? String ?? "",
                                                    localKey: g["localKey"] as? String,
                                                    tables: g["list"] as? [String] ?? []))
                    }
                }
                tabsOut.append(TabDef(name: t["name"] as? String ?? "",
                                      localKey: t["localKey"] as? String,
                                      type: type,
                                      tableKey: t["tableKey"] as? String,
                                      groups: groups))
            }
        }
        tabs = tabsOut

        // groups（顶层）
        var topGroups: [TableGroupDef] = []
        if let rawGroups = obj["groups"] as? [[String: Any]] {
            for g in rawGroups {
                topGroups.append(TableGroupDef(name: g["name"] as? String ?? "",
                                               localKey: g["localKey"] as? String,
                                               tables: g["list"] as? [String] ?? []))
            }
        }
        groups = topGroups
    }

    // MARK: 解析

    private static func parseAddr(_ value: Any?) -> UInt32? {
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            let hex = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") ? String(trimmed.dropFirst(2)) : trimmed
            return UInt32(hex, radix: 16)
        }
        if let n = value as? NSNumber { return n.uint32Value }
        return nil
    }

    private static func parseTable(key: String, dict: [String: Any]) -> TableDef {
        var fields: [FieldDef] = []
        if let rawFields = dict["fields"] as? [[String: Any]] {
            for (i, f) in rawFields.enumerated() {
                fields.append(parseField(dict: f, path: "\(key).\(i)"))
            }
        }
        var flag: FlagDef?
        if let f = dict["flag"] as? [String: Any], let addr = parseAddr(f["addr"]) {
            flag = FlagDef(addr: addr,
                           length: (f["length"] as? NSNumber)?.intValue ?? 0,
                           offset: (f["offset"] as? NSNumber)?.intValue ?? 0)
        }
        var staticNames: [String] = []
        if let dataList = dict["dataList"] as? [[String: Any]] {
            staticNames = dataList.map { $0["staticName"] as? String ?? "" }
        }
        return TableDef(key: key,
                        name: dict["name"] as? String ?? key,
                        localKey: dict["localKey"] as? String,
                        type: dict["type"] as? String ?? "group",
                        addr: parseAddr(dict["addr"]),
                        offset: (dict["offset"] as? NSNumber)?.intValue ?? 0,
                        byteSize: (dict["byteSize"] as? NSNumber)?.intValue,
                        maxCount: (dict["maxCount"] as? NSNumber)?.intValue,
                        fields: fields,
                        flag: flag,
                        listFields: dict["listFields"] as? [String] ?? [],
                        readAble: (dict["readAble"] as? Bool) ?? true,
                        writeAble: (dict["writeAble"] as? Bool) ?? true,
                        hiddenBy: dict["hiddenBy"] as? String,
                        staticNames: staticNames)
    }

    private static func parseField(dict: [String: Any], path: String) -> FieldDef {
        var children: [FieldDef] = []
        if let rawChildren = dict["fields"] as? [[String: Any]] {
            for (i, c) in rawChildren.enumerated() {
                children.append(parseField(dict: c, path: "\(path).\(i)"))
            }
        }
        let typeRaw = dict["type"] as? String ?? "unknown"
        let inputType = dict["inputType"] as? String
        let hidden = (dict["hidden"] as? Bool) ?? false
        let editable = (dict["editable"] as? Bool) ?? true
        let isStatic = (dict["isStatic"] as? Bool) ?? false
        // 处理 'hidden' 的输入
        let length = (dict["length"] as? NSNumber)?.intValue ?? 0
        let offset = (dict["offset"] as? NSNumber)?.intValue ?? 0
        let maxLength = (dict["maxLength"] as? NSNumber)?.intValue
        // relatedFields: "0"/"1"/… -> 关联字段key -> 规则
        var related: [Int: [String: RelatedFieldRule]] = [:]
        if let rawRelated = dict["relatedFields"] as? [String: Any] {
            for (k, v) in rawRelated {
                guard let tv = Int(k), let inner = v as? [String: Any] else { continue }
                var rules: [String: RelatedFieldRule] = [:]
                for (fk, fr) in inner {
                    guard let fd = fr as? [String: Any] else { continue }
                    rules[fk] = RelatedFieldRule(
                        value: (fd["value"] as? NSNumber)?.intValue,
                        optionKey: fd["optionKey"] as? String,
                        editable: fd["editable"] as? Bool)
                }
                if !rules.isEmpty { related[tv] = rules }
            }
        }
        return FieldDef(id: path,
                        name: dict["name"] as? String ?? "",
                        key: dict["key"] as? String ?? path,
                        localKey: dict["localKey"] as? String,
                        type: FieldKind(rawValue: typeRaw) ?? .unknown,
                        inputType: inputType,
                        length: length,
                        addr: parseAddr(dict["addr"]),
                        offset: offset,
                        defaultValue: dict["defaultValue"],
                        optionKey: dict["optionKey"] as? String,
                        relatedFields: related,
                        valueReadFormat: dict["valueReadFormat"] as? String,
                        valueWriteFormat: dict["valueWriteFormat"] as? String,
                        maxLength: maxLength,
                        helperText: dict["helperText"] as? String,
                        hidden: hidden,
                        editable: editable,
                        isStatic: isStatic,
                        children: children)
    }

    // MARK: 查询

    func table(_ key: String) -> TableDef? { tables[key] }

    func enumOptions(for optionKey: String?) -> [EnumOption] {
        guard let optionKey else { return [] }
        if let existing = enums[optionKey] { return existing }
        // 缺省枚举：num_1_32 / num_1_4 / num_0_60 之类按名称生成
        if optionKey.hasPrefix("num_") {
            let comps = optionKey.split(separator: "_")
            if comps.count == 3, let lo = Int(comps[1]), let hi = Int(comps[2]), hi >= lo, hi - lo < 1000 {
                return (lo...hi).enumerated().map { EnumOption(id: $0.offset, name: "\($0.element)", localKey: nil) }
            }
        }
        if optionKey.contains("segment_display") {
            return (0..<16).map { EnumOption(id: $0, name: "\($0)", localKey: nil) }
        }
        return []
    }
}

// MARK: - 应用内置机型注册表

enum RadioModels {
    static let supported: [(name: String, bundle: String, protocolName: String, asset: String)] = [
        ("UV-K10 Pro", "K8", "k8", "K8"),
        ("UV-K5", "UV5", "uv5", "UV5"),
        ("K82", "K82", "k82", "K82"),
    ]

    static func loadSchema(model: String = "K8") -> RadioSchema? {
        let asset = supported.first(where: { $0.bundle == model })?.asset ?? "K8"
        guard let url = Bundle.main.url(forResource: asset, withExtension: "json") else { return nil }
        return RadioSchema(url: url)
    }
}
