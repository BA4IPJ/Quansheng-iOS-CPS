import SwiftUI

// MARK: - 通用小组件

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
    }
}

struct ProgressOverlay: View {
    @EnvironmentObject private var app: AppModel
    var body: some View {
        if app.controller.isBusy {
            VStack(spacing: 12) {
                ProgressView(value: app.controller.progress)
                    .progressViewStyle(.linear)
                    .frame(width: 220)
                let pct = Int(round(app.controller.progress * 100))
                Text("\(app.controller.progressText.isEmpty ? L10n.s("common.loading", "处理中…") : app.controller.progressText)  \(pct)%")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(radius: 12)
        }
    }
}

struct ErrorAlertModifier: ViewModifier {
    @EnvironmentObject private var app: AppModel
    func body(content: Content) -> some View {
        content.alert(L10n.s("common.tip", "提示"), isPresented: Binding(
            get: { app.alertMessage != nil },
            set: { if !$0 { app.alertMessage = nil } }
        )) {
            Button(L10n.s("common.confirm", "确定"), role: .cancel) { app.alertMessage = nil }
        } message: {
            Text(app.alertMessage ?? "")
        }
    }
}

extension View {
    func appErrorAlert() -> some View { modifier(ErrorAlertModifier()) }
}

// MARK: - 统一保存按钮（所有参数编辑页共用）

struct SaveToolbar: ViewModifier {
    @EnvironmentObject private var app: AppModel

    func body(content: Content) -> some View {
        let controller = app.controller
        let store = controller.store
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(L10n.s("common.save", "保存")) {
                    Task { await saveChanges() }
                }
                .disabled(controller.isBusy || store.dirtyCount == 0)
            }
        }
    }

    private func saveChanges() async {
        // 先收起键盘，让正在编辑的 TextField 提交到缓存（本地），不直接写对讲机
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let store = app.controller.store
        let pending = store.dirtyCount
        if pending == 0 {
            app.alertMessage = L10n.s("deviceEdit.no_changes", "没有需要保存的修改")
        } else {
            app.alertMessage = String(format: L10n.s("deviceEdit.cached", "已缓存 %d 处修改，请在设备页点「写入」真正写回对讲机"), pending)
        }
    }
}

extension View {
    func saveToolbar() -> some View { modifier(SaveToolbar()) }
}

// MARK: - 字段编辑行

struct FieldEditorRow: View {
    @EnvironmentObject private var app: AppModel
    let field: FieldDef
    let absoluteAddress: UInt32
    /// 所在表与列表项基址，用于解析 relatedFields 联动（亚音类型 ↔ 数值）
    var relatedTable: TableDef? = nil
    var relatedBase: UInt32? = nil
    var onEdited: (() -> Void)? = nil

    @StateValue private var text: String = ""
    @FocusState private var focused: Bool

    private var store: RadioStore { app.controller.store }

    private func currentValue() -> FieldValue? {
        store.fieldValue(field, absoluteAddr: absoluteAddress)
    }

    /// 类型字段联动后的生效选项表（如亚音数值随类型切换 模拟/数字/无）
    private var effectiveOptionKey: String? {
        guard let t = relatedTable else { return field.optionKey }
        return store.effectiveOptionKey(for: field, table: t, base: relatedBase) ?? field.optionKey
    }

    private func fieldTitle() -> String {
        if let k = field.localKey, let s = L10n.t(k) { return s }
        return field.name
    }

    private func optionTitle(_ option: EnumOption) -> String {
        if let k = option.localKey, let s = L10n.t(k) { return s }
        return option.name
    }

    var body: some View {
        let value = currentValue()
        Group {
            switch field.inputType {
            case "toggle":
                Toggle(isOn: Binding(
                    get: { if case let .int(v)? = currentValue() { return v != 0 } else { return false } },
                    set: { newVal in
                        _ = store.setFieldValue(field, absoluteAddr: absoluteAddress, value: .int(newVal ? 1 : 0))
                        onEdited?()
                    }
                )) {
                    fieldLabel
                }
            case "picker":
                if field.optionKey != nil, field.type != .string || field.optionKey != nil {
                    pickerRow(title: fieldTitle(), value: value)
                } else {
                    numberRow(title: fieldTitle(), value: value)
                }
            default:
                if field.type == .int || field.type == .bool {
                    numberRow(title: fieldTitle(), value: value)
                } else {
                    textRow(title: fieldTitle(), value: value)
                }
            }
        }
        .onAppear { syncText(value) }
        .onChange(of: store.revision) { _, _ in
            if !focused { syncText(currentValue()) }
        }
    }

    private var fieldLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(fieldTitle())
            if let helper = field.helperText, !helper.isEmpty {
                Text(helper).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func pickerRow(title: String, value: FieldValue?) -> some View {
        let options = app.controller.schema.enumOptions(for: effectiveOptionKey)
        let currentIndex: Int = {
            if case let .int(v)? = value { return v }
            return 0
        }()
        HStack {
            Text(title)
            Spacer()
            Menu {
                if options.isEmpty {
                    Text(L10n.s("common.no_options", "无可选项"))
                }
                ForEach(options) { opt in
                    Button {
                        _ = store.setFieldValue(field, absoluteAddr: absoluteAddress, value: .int(opt.id))
                        // 类型字段变更时联动写入关联字段默认值（如亚音类型→数值）
                        if let t = relatedTable {
                            _ = store.applyRelatedFields(of: field, newValue: opt.id, table: t, base: relatedBase)
                        }
                        onEdited?()
                    } label: {
                        if opt.id == currentIndex {
                            Label(optionTitle(opt), systemImage: "checkmark")
                        } else {
                            Text(optionTitle(opt))
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(displayOption(options: options, index: currentIndex, raw: value))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .contentShape(Rectangle())
    }

    private func displayOption(options: [EnumOption], index: Int, raw: FieldValue?) -> String {
        // 枚举 id 即真实存储值（如 CTCSS 670），按 id 匹配而非下标
        if let opt = options.first(where: { $0.id == index }) {
            return optionTitle(opt)
        }
        if case let .int(v)? = raw { return "\(v)" }
        return "—"
    }

    @ViewBuilder
    private func numberRow(title: String, value: FieldValue?) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("", text: $text)
                .keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 140)
                .focused($focused)
                .onSubmit { commitNumber() }
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commitNumber() }
                }
                .onDisappear { commitNumber() }
        }
    }

    private func commitNumber() {
        var raw = text.trimmingCharacters(in: .whitespaces)
        // 去掉可能存在的单位
        raw = raw.replacingOccurrences(of: "MHZ", with: "").replacingOccurrences(of: "MHz", with: "")
        raw = raw.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { syncText(currentValue()); return }
        if field.isFrequency {
            guard let mhz = ValueCodec.parseFrequency(raw), mhz >= 0 else { syncText(currentValue()); return }
            let fixed = ValueCodec.formatFrequency(mhz)
            if store.setFieldValue(field, absoluteAddr: absoluteAddress, value: .text(fixed)) {
                onEdited?()
                syncText(currentValue())
            }
        } else {
            guard let v = Int(raw) else { syncText(currentValue()); return }
            if store.setFieldValue(field, absoluteAddr: absoluteAddress, value: .int(v)) {
                onEdited?()
                syncText(currentValue())
            }
        }
    }

    @ViewBuilder
    private func textRow(title: String, value: FieldValue?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextField(placeholderText(), text: $text, axis: field.inputType == "textarea" ? .vertical : .horizontal)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit { commitText() }
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commitText() }
                }
                .onDisappear { commitText() }
            if let helper = field.helperText, !helper.isEmpty {
                Text(helper).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func placeholderText() -> String {
        if field.isFrequency { return "MHz" }
        if let m = field.maxLength { return L10n.formatOr("table.max_length", "最多 {} 字", ["\(m)"]) }
        return ""
    }

    private func commitText() {
        let value: FieldValue
        if field.isFrequency {
            let raw = text.trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, let mhz = ValueCodec.parseFrequency(raw), mhz >= 0 else {
                syncText(currentValue())
                return
            }
            value = .text(ValueCodec.formatFrequency(mhz))
        } else {
            value = .text(text)
        }
        if store.setFieldValue(field, absoluteAddr: absoluteAddress, value: value) {
            onEdited?()
            syncText(currentValue())
        }
    }

    private func syncText(_ value: FieldValue?) {
        switch value {
        case let .text(t)?: text = t
        case let .int(v)?: text = field.inputType == "toggle" ? (v != 0 ? "1" : "0") : "\(v)"
        case nil: text = ""
        }
    }
}

// MARK: - 表单表（group / 单条记录）

struct TableFormView: View {
    @EnvironmentObject private var app: AppModel
    let tableKey: String
    var baseAddress: UInt32? = nil
    var onEdited: (() -> Void)? = nil

    var body: some View {
        let controller = app.controller
        let store = controller.store
        Group {
            if let table = controller.schema.table(tableKey) {
                let fields = table.editableFields()
                let loaded = isLoaded(table: table, store: store)
                List {
                    if !loaded {
                        Section {
                            Label(L10n.s("deviceEdit.not_loaded", "尚未从设备读取该页数据，请先返回设备页读取"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .font(.footnote)
                        }
                    }
                    Section {
                        ForEach(fields) { f in
                            if let addr = address(for: f, table: table) {
                                FieldEditorRow(field: f, absoluteAddress: addr,
                                               relatedTable: table,
                                               relatedBase: baseAddress ?? table.addr,
                                               onEdited: onEdited)
                            }
                        }
                    } header: {
                        Text(controller.localizedTableName(table))
                    } footer: {
                        if let helper = fields.first?.helperText, fields.count <= 2 {
                            Text(helper).font(.caption)
                        }
                    }
                }
            } else {
                Text(L10n.s("common.not_found", "未找到配置"))
                    .foregroundStyle(.secondary)
            }
        }
        .saveToolbar()
    }

    private func address(for field: FieldDef, table: TableDef) -> UInt32? {
        if let b = baseAddress {
            return b + UInt32(field.offset)
        }
        if let a = field.addr { return a + UInt32(field.offset) }
        guard let a = table.addr, !(table.type == "group" && a == 0) else { return nil }
        return a + UInt32(field.offset)
    }

    private func isLoaded(table: TableDef, store: RadioStore) -> Bool {
        if let base = baseAddress {
            let fields = table.editableFields()
            if let f = fields.first { return store.isRangeLoaded(base + UInt32(f.offset), max(1, f.length)) }
            return store.isRangeLoaded(base, max(1, table.byteSize ?? 64))
        }
        let ranges = store.readRanges(for: table)
        if ranges.isEmpty { return true }
        return ranges.allSatisfy { store.isRangeLoaded($0.addr, $0.length) }
    }
}
