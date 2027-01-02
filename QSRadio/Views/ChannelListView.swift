import SwiftUI

struct ChannelListView: View {
    @EnvironmentObject private var app: AppModel
    @StateValue private var search = ""
    @StateValue private var showEmpty = false
    @StateValue private var deleteTarget: Int?

    private var controller: RadioController { app.controller }
    private var table: TableDef? { controller.schema.table("channel_list") }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        let count = table?.maxCount ?? 0
        let loaded = table.map { t in
            store.readRanges(for: t).allSatisfy { store.isRangeLoaded($0.addr, $0.length) }
        } ?? false
        // 过滤统一在 indices 里完成，保证 onMove 的行号与实际信道槽位一致
        let indices = (0..<count).filter { (showEmpty || controller.isChannelUsed($0)) && matches(index: $0) }

        Group {
            if loaded {
                List {
                    ForEach(indices, id: \.self) { index in
                        NavigationLink {
                            ChannelEditView(index: index)
                        } label: {
                            channelRow(index: index)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteTarget = index
                            } label: {
                                Label(L10n.s("common.delete", "删除"), systemImage: "trash")
                            }
                        }
                    }
                    .onMove { src, dst in
                        controller.moveChannels(displayOrder: indices, fromOffsets: src, toOffset: dst)
                    }
                }
                .searchable(text: $search, prompt: L10n.s("common.search", "搜索"))
                .confirmationDialog(L10n.s("channel.delete_confirm_title", "确认删除"),
                                    isPresented: Binding(
                                        get: { deleteTarget != nil },
                                        set: { if !$0 { deleteTarget = nil } }),
                                    titleVisibility: .visible) {
                    Button(role: .destructive) {
                        if let i = deleteTarget { controller.deleteChannel(i) }
                        deleteTarget = nil
                    } label: {
                        Text(L10n.formatOr("channel.delete_item", "删除信道 {}", ["\(String(format: "%03d", (deleteTarget ?? 0) + 1))"]))
                    }
                    Button(L10n.s("common.cancel", "取消"), role: .cancel) { deleteTarget = nil }
                } message: {
                    Text(L10n.s("channel.delete_confirm_msg", "删除后需点右上角保存才会写回对讲机"))
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.s("deviceEdit.not_loaded_title", "尚未读取信道数据"), systemImage: "list.number")
                } description: {
                    Text(L10n.s("deviceEdit.not_loaded_desc", "请先读取对讲机的信道数据"))
                } actions: {
                    Button {
                        Task {
                            do { try await controller.ensureTableLoaded("channel_list") }
                            catch { app.alertMessage = error.localizedDescription }
                        }
                    } label: {
                        if controller.isBusy { ProgressView() } else { Text(L10n.s("device.read_data", "读取设备数据")) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy)
                }
            }
        }
        .navigationTitle(L10n.s("table.channel_list_name", "信道列表"))
        .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 12) {
                            EditButton()
                            Button {
                                showEmpty.toggle()
                            } label: {
                                Image(systemName: showEmpty ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            }
                            .help(showEmpty ? L10n.s("channel.filter_valid_only", "仅显示有效信道") : L10n.s("channel.filter_show_all", "显示全部信道"))
                            Button {
                                addChannel()
                            } label: {
                                Label(L10n.s("common.add", "新增"), systemImage: "plus")
                            }
                        }
                        .disabled(!loaded)
                    }
                }
        .task {
            if !loaded && !controller.isBusy && controller.radio.isConnected {
                do { try await controller.ensureTableLoaded("channel_list") }
                catch { controller.addLog(L10n.formatOr("channel.read_failed_log", "读取信道失败: {}", [error.localizedDescription])) }
            }
        }
    }

    /// 过滤 0x79/0xFF 填充解码出的 "yyyyyyyy" 等无效名称
    private func sanitizeName(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "—" { return "" }
        let chars = Array(s)
        if chars.count >= 6, Set(chars).count == 1 { return "" }
        if s.filter({ $0 == "y" }).count >= 6 { return "" }
        return s
    }

    private func name(for index: Int) -> String {
        guard let t = table, let base = t.itemBaseAddress(index: index),
              let f = t.field(key: "name"), let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) else { return "" }
        return sanitizeName(ValueCodec.describe(f, value: v))
    }

    private func rxFrequency(for index: Int) -> String {
        guard let t = table, let base = t.itemBaseAddress(index: index),
              let f = t.field(key: "receiveFrequency"),
              let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) else { return "" }
        let s = ValueCodec.describe(f, value: v)
        // 0xFFFFFFFF 会解出 42949.67295 MHz，视为未初始化空信道
        guard let mhz = Double(s), mhz > 0, mhz < 1000 else { return "" }
        return s
    }

    private func matches(index: Int) -> Bool {
        if search.isEmpty { return true }
        let q = search.uppercased()
        let num = String(format: "CH%03d", index + 1)
        return num.contains(q) || name(for: index).uppercased().contains(q) || rxFrequency(for: index).contains(q) || "\(index + 1)".contains(q)
    }

    @ViewBuilder
    private func channelRow(index: Int) -> some View {
        let used = controller.isChannelUsed(index)
        let n = name(for: index)
        let f = rxFrequency(for: index)
        HStack(spacing: 12) {
            Text(String(format: "%03d", index + 1))
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .foregroundStyle(used ? Color.accentColor : Color.secondary)
                .frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(n.isEmpty ? L10n.s("table.empty_channel", "空闲信道") : n)
                    .font(.body.weight(used ? .medium : .regular))
                    .foregroundStyle(used ? .primary : .secondary)
                    .lineLimit(1)
                Text(f.isEmpty ? "— MHz" : "\(f) MHz")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if used {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.accentColor.opacity(0.8))
                    .font(.caption)
            }
        }
        .opacity(used ? 1.0 : 0.65)
    }

    private func addChannel() {
        guard let count = table?.maxCount else { return }
        let firstFree = (0..<count).first { !controller.isChannelUsed($0) }
        guard let idx = firstFree else {
            app.alertMessage = L10n.s("deviceEdit.no_free_channel", "没有空闲信道")
            return
        }
        // 全记录初始化：清零 + schema 默认值 + 名称/430.000/静噪 2，最后按频率算频段标志
        controller.initializeChannelDefaults(idx, overwriteBasics: true)
        controller.setChannelUsed(idx, used: true)
        app.alertMessage = nil
        controller.addLog(L10n.formatOr("channel.added_log", "已新增信道 {}（默认 430.000MHz，静噪 2），请点击进入编辑后写入", ["\(idx + 1)"]))
    }
}

struct ChannelEditView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let index: Int
    @StateValue private var confirmDelete = false

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }
    private var table: TableDef? { controller.schema.table("channel_list") }

    var body: some View {
        let _ = store.revision
        Group {
            if let t = table, let base = t.itemBaseAddress(index: index) {
                let fields = t.recordFields()
                List {
                    Section {
                        ForEach(fields) { f in
                            FieldEditorRow(field: f, absoluteAddress: base + UInt32(f.offset),
                                           relatedTable: t, relatedBase: base,
                                           onEdited: {
                                               // 频率等修改后重算频段标志，保证标志与频率一致
                                               controller.setChannelUsed(index, used: true)
                                           })
                        }
                    } header: {
                        Text(String(format: "CH%03d", index + 1))
                    } footer: {
                        Text(L10n.s("channel.edit_tip", "修改后会自动标记为待写入，可在对讲机页或本页写入"))
                    }
                    Section {
                        Toggle(L10n.s("channel.used", "启用该信道"), isOn: Binding(
                            get: { controller.isChannelUsed(index) },
                            set: { controller.setChannelUsed(index, used: $0) }
                        ))
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label(L10n.s("channel.delete", "删除该信道"), systemImage: "trash")
                        }
                    }
                    Section {
                        Button {
                            Task {
                                do {
                                    try await controller.writeDirty()
                                    app.alertMessage = L10n.s("deviceEdit.saved", "已保存到对讲机")
                                } catch { app.alertMessage = error.localizedDescription }
                            }
                        } label: {
                            Label(L10n.formatOr("device.write_data", "写入修改 ({})", ["\(store.dirtyCount)"]), systemImage: "square.and.arrow.up")
                        }
                        .disabled(controller.isBusy || store.dirtyCount == 0)
                    }
                }
                .confirmationDialog(L10n.s("channel.delete_confirm_title", "确认删除"),
                                    isPresented: $confirmDelete,
                                    titleVisibility: .visible) {
                    Button(L10n.s("channel.delete", "删除该信道"), role: .destructive) {
                        controller.deleteChannel(index)
                        dismiss()
                    }
                    Button(L10n.s("common.cancel", "取消"), role: .cancel) {}
                } message: {
                    Text(L10n.s("channel.delete_confirm_msg", "删除后需点右上角保存才会写回对讲机"))
                }
            } else {
                Text(L10n.s("common.not_found", "未找到配置")).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(L10n.s("channel.edit_title", "编辑信道"))
        .navigationBarTitleDisplayMode(.inline)
        .saveToolbar()
        .task(id: index) {
            await controller.ensureChannelPageLoaded(index)
            if controller.isChannelUninitialized(index) {
                controller.initializeChannelDefaults(index, overwriteBasics: false)
                controller.addLog(L10n.formatOr("channel.init_log", "信道 {} 记录未初始化，已补默认值，点保存后写回", ["\(index + 1)"]))
            }
            controller.syncChannelFlag(index)
        }
    }
}

// MARK: - VFO 频率模式

struct VfoListView: View {
    @EnvironmentObject private var app: AppModel

    private var controller: RadioController { app.controller }
    private var table: TableDef? { controller.schema.table("vfo") }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        let loaded = table.map { t in store.readRanges(for: t).allSatisfy { store.isRangeLoaded($0.addr, $0.length) } } ?? false
        Group {
            if loaded, let t = table {
                let count = t.maxCount ?? 0
                List {
                    ForEach(0..<count, id: \.self) { index in
                        NavigationLink {
                            VfoEditView(index: index)
                        } label: {
                            HStack {
                                Text(staticName(t, index))
                                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                                    .frame(width: 64, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(freq(t, index).isEmpty ? "— MHz" : "\(freq(t, index)) MHz")
                                        .font(.body.monospacedDigit())
                                    Text(mode(t, index))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.s("deviceEdit.not_loaded_title", "尚未读取频率模式数据"), systemImage: "dial.high")
                } description: {
                    Text(L10n.s("deviceEdit.not_loaded_desc", "请先读取对讲机数据"))
                } actions: {
                    Button(L10n.s("device.read_data", "读取设备数据")) {
                        Task { try? await controller.ensureTableLoaded("vfo") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy)
                }
            }
        }
        .navigationTitle(L10n.s("tab.frequency_mode", "频率模式"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !loaded && !controller.isBusy && controller.radio.isConnected {
                try? await controller.ensureTableLoaded("vfo")
            }
        }
    }

    private func staticName(_ t: TableDef, _ index: Int) -> String {
        if index < t.staticNames.count, !t.staticNames[index].isEmpty { return t.staticNames[index] }
        return "VFO\(index + 1)"
    }

    private func freq(_ t: TableDef, _ index: Int) -> String {
        guard let base = t.itemBaseAddress(index: index), let f = t.field(key: "receiveFrequency") ?? t.field(key: "diffFrequency"),
              let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) else { return "" }
        let s = ValueCodec.describe(f, value: v)
        return s == "0.000" || s == "0" ? "" : s
    }

    private func mode(_ t: TableDef, _ index: Int) -> String {
        guard let base = t.itemBaseAddress(index: index) else { return "" }
        var parts: [String] = []
        if let f = t.field(key: "bandwidth"), let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) {
            let opts = controller.schema.enumOptions(for: f.optionKey)
            if case let .int(i) = v, let opt = opts.first(where: { $0.id == i }) { parts.append(opt.name) }
        }
        if let f = t.field(key: "power"), let v = store.fieldValue(f, absoluteAddr: base + UInt32(f.offset)) {
            let opts = controller.schema.enumOptions(for: f.optionKey)
            if case let .int(i) = v, let opt = opts.first(where: { $0.id == i }) { parts.append(opt.name) }
        }
        return parts.joined(separator: " · ")
    }
}

struct VfoEditView: View {
    @EnvironmentObject private var app: AppModel
    let index: Int

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        Group {
            if let t = controller.schema.table("vfo"), let base = t.itemBaseAddress(index: index) {
                let fields = t.recordFields()
                List {
                    Section {
                        ForEach(fields) { f in
                            FieldEditorRow(field: f, absoluteAddress: base + UInt32(f.offset),
                                           relatedTable: t, relatedBase: base)
                        }
                    } header: {
                        Text(index < t.staticNames.count && !t.staticNames[index].isEmpty ? t.staticNames[index] : "VFO\(index + 1)")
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
