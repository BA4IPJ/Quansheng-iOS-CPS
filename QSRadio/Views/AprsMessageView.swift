import SwiftUI

struct AprsMessageView: View {
    @EnvironmentObject private var app: AppModel
    @DefaultsValue("aprs.targetOverride") private var targetOverride: String = ""
    @StateValue private var target: String = ""
    @StateValue private var message: String = ""
    @StateValue private var history: [SentItem] = []
    @StateValue private var showPreMessages = false

    struct SentItem: Identifiable {
        let id = UUID()
        let target: String
        let text: String
        let time: Date
        let packetHex: String
    }

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        NavigationStack {
            List {
                composeSection
                packetPreviewSection
                historySection
            }
            .navigationTitle(L10n.s("aprs_message.page_title", "APRS 短信"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPreMessages = true
                    } label: {
                        Label(L10n.s("aprs_message.templates", "预制短信"), systemImage: "text.bubble")
                    }
                    .disabled(controller.store.readRanges(for: controller.schema.table("pre_message_settings") ?? emptyTable).isEmpty)
                }
            }
            .sheet(isPresented: $showPreMessages) {
                PreMessagePicker { text in
                    message = text
                    showPreMessages = false
                }
            }
            .onAppear {
                if target.isEmpty {
                    let identity = controller.aprsIdentity()
                    let defaultTarget = targetOverride.isEmpty ? identity.target.call + (identity.target.ssid > 0 ? "-\(identity.target.ssid)" : "") : targetOverride
                    target = defaultTarget == "APRS" ? "" : defaultTarget
                }
            }
        }
    }

    private var emptyTable: TableDef {
        TableDef(key: "", name: "", localKey: nil, type: "group", addr: nil, offset: 0, byteSize: nil, maxCount: nil,
                 fields: [], flag: nil, listFields: [], readAble: false, writeAble: false, hiddenBy: nil, staticNames: [])
    }

    // MARK: 编辑区

    private var composeSection: some View {
        Section {
            HStack {
                Text(L10n.s("aprs_message.target", "接收呼号"))
                    .foregroundStyle(.secondary)
                TextField("BG1ABC-9 / APRS", text: $target)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(L10n.s("aprs_message.message", "消息内容（最多 67 字符）"), text: $message, axis: .vertical)
                    .lineLimit(3...6)
                    .onChange(of: message) { _, newValue in
                        if newValue.count > 67 { message = String(newValue.prefix(67)) }
                    }
                Text("\(message.count)/67")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            Button {
                send()
            } label: {
                Label(L10n.s("aprs_message.send", "发送 APRS 短信"), systemImage: "paperplane.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend)
        } header: {
            Text(L10n.s("aprs_message.compose", "编辑短信"))
        } footer: {
            Text(canSend ? L10n.s("aprs_message.send_tip", "短信会封装为 AX.25 UI 帧并通过对讲机发射") : sendHint)
                .font(.caption)
        }
    }

    private var canSend: Bool {
        !message.trimmingCharacters(in: .whitespaces).isEmpty && !target.trimmingCharacters(in: .whitespaces).isEmpty && controller.isProtocolReady && !controller.isBusy
    }

    private var sendHint: String {
        if !controller.radio.isConnected { return L10n.s("aprs_message.hint_connect", "请先连接对讲机并完成握手") }
        if !controller.isProtocolReady { return L10n.s("aprs_message.hint_handshake", "请先在设备页完成握手") }
        return L10n.s("aprs_message.hint_input", "请输入接收呼号与消息内容")
    }

    // MARK: 帧预览

    private var packetPreviewSection: some View {
        let packet = buildPacket()
        return Section {
            if let packet {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(L10n.s("aprs_message.packet_len", "AX.25 帧长度"), value: "\(packet.count) 字节")
                    Text(packet.hexString())
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(String(bytes: packet, encoding: .ascii) ?? "")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(3)
                }
            } else {
                Text(L10n.s("aprs_message.preview_empty", "填写接收呼号与内容后显示 AX.25 帧预览"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.s("aprs_message.preview", "帧预览"))
        }
    }

    private func buildPacket() -> [UInt8]? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = target.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !text.isEmpty, !tgt.isEmpty else { return nil }
        let identity = controller.aprsIdentity()
        var (sourceCall, sourceSsid) = identity.source
        let override = UserDefaults.standard.string(forKey: "aprs.callsignOverride") ?? ""
        if !override.isEmpty {
            let parts = K8Aprs.splitCall(override)
            sourceCall = parts.0
            sourceSsid = parts.1
        }
        let targetParts = K8Aprs.splitCall(tgt)
        let packet = K8Aprs.messagePacket(target: targetParts, text: text, source: (sourceCall, sourceSsid), path: identity.path)
        return packet
    }

    // MARK: 发送

    private func send() {
        guard let packet = buildPacket() else { return }
        let t = target
        let m = message
        Task {
            do {
                try await controller.sendAprsPacket(packet)
                await MainActor.run {
                    history.insert(SentItem(target: t, text: m, time: Date(), packetHex: packet.hexString()), at: 0)
                    message = ""
                    targetOverride = t
                }
            } catch {
                app.alertMessage = error.localizedDescription
            }
        }
    }

    // MARK: 历史

    @ViewBuilder
    private var historySection: some View {
        if !history.isEmpty {
            Section {
                ForEach(history) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("→ \(item.target)").font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(item.time.formatted(date: .omitted, time: .standard))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(item.text).font(.callout)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text(L10n.s("aprs_message.history", "本次发送记录"))
            }
        }
    }
}

/// 预制短信选择器
struct PreMessagePicker: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let onSelect: (String) -> Void

    private var controller: RadioController { app.controller }
    private var store: RadioStore { controller.store }

    var body: some View {
        let _ = store.revision
        NavigationStack {
            List {
                if let t = controller.schema.table("pre_message_settings") {
                    let count = t.maxCount ?? 0
                    let loaded = store.readRanges(for: t).allSatisfy { store.isRangeLoaded($0.addr, $0.length) }
                    if !loaded {
                        ContentUnavailableView {
                            Label(L10n.s("deviceEdit.not_loaded_title", "尚未读取预制短信"), systemImage: "text.bubble")
                        } actions: {
                            Button(L10n.s("device.read_data", "读取设备数据")) {
                                Task { try? await controller.ensureTableLoaded("pre_message_settings") }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        ForEach(0..<count, id: \.self) { index in
                            if let base = t.itemBaseAddress(index: index), let f = t.field(key: "text") {
                                let text = readText(f, base + UInt32(f.offset))
                                if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                                    Button {
                                        onSelect(text)
                                    } label: {
                                        HStack {
                                            Text("\(index + 1)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                            Text(text).lineLimit(2)
                                            Spacer()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L10n.s("aprs_message.templates", "预制短信"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.s("common.close", "关闭")) { dismiss() }
                }
            }
        }
    }

    private func readText(_ f: FieldDef, _ addr: UInt32) -> String {
        guard case let .text(s)? = store.fieldValue(f, absoluteAddr: addr) else { return "" }
        return s
    }
}
