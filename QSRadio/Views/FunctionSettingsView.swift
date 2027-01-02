import SwiftUI

struct FunctionSettingsView: View {
    @EnvironmentObject private var app: AppModel

    private var schema: RadioSchema { app.controller.schema }
    private var groups: [TableGroupDef] {
        schema.tabs.first(where: { $0.type == "group" })?.groups ?? schema.groups
    }

    var body: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.tables, id: \.self) { key in
                        if let t = schema.table(key) {
                            NavigationLink {
                                TableContainerView(tableKey: key)
                            } label: {
                                Label(app.controller.localizedTableName(t), systemImage: icon(for: t))
                            }
                        }
                    }
                } header: {
                    Text(groupTitle(group))
                }
            }
        }
        .navigationTitle(L10n.s("tab.function_settings", "功能设置"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func groupTitle(_ g: TableGroupDef) -> String {
        if let k = g.localKey, let s = L10n.t(k) { return s }
        return g.name
    }

    private func icon(for t: TableDef) -> String {
        switch t.type {
        case "list": return "list.bullet"
        case "band": return "waveform.path"
        default: return "gearshape.2"
        }
    }
}

/// 按表类型路由到对应编辑界面，并负责按需读取
struct TableContainerView: View {
    @EnvironmentObject private var app: AppModel
    let tableKey: String

    var body: some View {
        let controller = app.controller
        Group {
            if let t = controller.schema.table(tableKey) {
                if t.isList {
                    ListTableView(tableKey: tableKey)
                } else if t.key == "open_image" {
                    OpenImageView()
                } else {
                    TableFormView(tableKey: tableKey)
                }
            } else {
                Text(L10n.s("common.not_found", "未找到配置")).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(controller.schema.table(tableKey).map { controller.localizedTableName($0) } ?? tableKey)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard controller.radio.isConnected, !controller.isBusy else { return }
            do { try await controller.ensureTableLoaded(tableKey) }
            catch { controller.addLog("读取 \(tableKey) 失败: \(error.localizedDescription)") }
        }
    }
}

/// 通用列表表（扫描列表、DTMF/5Tone 联系人、预制短信、频段组等）
struct ListTableView: View {
    @EnvironmentObject private var app: AppModel
    let tableKey: String

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        let table = controller.schema.table(tableKey)
        let loaded = table.map { t in store.readRanges(for: t).allSatisfy { store.isRangeLoaded($0.addr, $0.length) } } ?? false
        Group {
            if let t = table, loaded {
                let count = t.maxCount ?? 0
                List {
                    ForEach(0..<count, id: \.self) { index in
                        NavigationLink {
                            ListRecordEditView(tableKey: tableKey, index: index)
                        } label: {
                            HStack {
                                Text("\(index + 1)")
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, alignment: .leading)
                                Text(preview(t, index))
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                    }
                }
            } else if table != nil {
                ContentUnavailableView {
                    Label(L10n.s("deviceEdit.not_loaded_title", "尚未读取数据"), systemImage: "tray")
                } description: {
                    Text(L10n.s("deviceEdit.not_loaded_desc", "请先读取对讲机数据"))
                } actions: {
                    Button(L10n.s("device.read_data", "读取设备数据")) {
                        Task { try? await controller.ensureTableLoaded(tableKey) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy)
                }
            }
        }
    }

    private func preview(_ t: TableDef, _ index: Int) -> String {
        guard let base = t.itemBaseAddress(index: index) else { return "" }
        let fields = t.recordFields()
        var parts: [String] = []
        for f in fields {
            guard let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) else { continue }
            let s = display(f, v)
            if !s.isEmpty && s != "—" { parts.append(s) }
            if parts.count >= 3 { break }
        }
        if parts.isEmpty { return L10n.s("table.empty_item", "（空）") }
        return parts.joined(separator: " · ")
    }

    private func display(_ f: FieldDef, _ v: FieldValue) -> String {
        switch v {
        case let .int(i):
            if f.inputType == "toggle" { return i != 0 ? "ON" : "" }
            if f.inputType == "picker" {
                let opts = controller.schema.enumOptions(for: f.optionKey)
                if let opt = opts.first(where: { $0.id == i }) {
                    if let k = opt.localKey, let s = L10n.t(k) { return s }
                    return opt.name
                }
            }
            return "\(i)"
        case let .text(t):
            return t.trimmingCharacters(in: .whitespaces)
        }
    }
}

struct ListRecordEditView: View {
    @EnvironmentObject private var app: AppModel
    let tableKey: String
    let index: Int

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        Group {
            if let t = controller.schema.table(tableKey), let base = t.itemBaseAddress(index: index) {
                let fields = t.recordFields()
                List {
                    Section {
                        ForEach(fields) { f in
                            FieldEditorRow(field: f, absoluteAddress: base + UInt32(f.offset),
                                           relatedTable: t, relatedBase: base)
                        }
                        if fields.isEmpty {
                            Text(L10n.s("deviceEdit.no_editable_field", "该项目前不支持在此编辑")).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("\(controller.localizedTableName(t)) #\(index + 1)")
                    } footer: {
                        Text(L10n.s("channel.edit_tip", "修改后会自动标记为待写入，点右上角保存"))
                    }
                }
            } else {
                Text(L10n.s("common.not_found", "未找到配置")).foregroundStyle(.secondary)
            }
        }
        .saveToolbar()
    }
}

/// 开机图片：数据量 1032 字节（128x64 单色位图），此处展示原始数据与说明
struct OpenImageView: View {
    @EnvironmentObject private var app: AppModel

    var body: some View {
        let store = app.controller.store
        let _ = store.revision
        let table = app.controller.schema.table("open_image")
        let field = table?.fields.first
        let addr = field?.addr ?? table?.addr ?? 0
        let length = field?.length ?? 1032
        let bytes = store.readBytes(addr, length)
        List {
            Section {
                if let bytes {
                    LabeledContent(L10n.s("imageEdit.length", "数据长度"), value: L10n.formatOr("imageEdit.bytes", "{} 字节", ["\(bytes.count)"]))
                    LabeledContent(L10n.s("imageEdit.address", "起始地址"), value: String(format: "0x%05X", addr))
                    Text(bytes.prefix(256).map { String(format: "%02X", $0) }.joined(separator: " "))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.s("deviceEdit.not_loaded", "尚未从设备读取该页数据，请先读取设备数据")).foregroundStyle(.orange)
                }
            } header: {
                Text(L10n.s("table.open_image_name", "开机图片"))
            } footer: {
                Text(L10n.s("imageEdit.tip", "开机图片为 128×64 单色位图数据。当前版本支持读取与模板收发，图像编辑请使用官方工具或后续版本。"))
                    .font(.caption)
            }
        }
    }
}
