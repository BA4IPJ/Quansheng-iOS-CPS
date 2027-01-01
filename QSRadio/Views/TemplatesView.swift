import SwiftUI
import UniformTypeIdentifiers

struct TemplatesView: View {
    @EnvironmentObject private var app: AppModel
    @StateValue private var templates: [RadioTemplate] = []
    @StateValue private var showSaveAlert = false
    @StateValue private var newName = ""
    @StateValue private var showImporter = false
    @StateValue private var showApplyConfirm = false
    @StateValue private var pendingApply: RadioTemplate?

    private var controller: RadioController { app.controller }

    var body: some View {
        List {
            Section {
                Button {
                    newName = defaultName()
                    showSaveAlert = true
                } label: {
                    Label(L10n.s("template.save_current", "保存当前数据为模板"), systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(controller.store.pages.isEmpty)

                Button {
                    showImporter = true
                } label: {
                    Label(L10n.s("template.import", "导入模板文件"), systemImage: "square.and.arrow.down")
                }
            } header: {
                Text(L10n.s("template.management", "模板管理"))
            } footer: {
                Text(L10n.s("template.tip", "模板保存了从对讲机读取的全部参数页。应用模板后，回到设备页点击“写入修改”即可写入对讲机。支持导入 JSON 模板文件。"))
                    .font(.caption)
            }

            Section {
                if templates.isEmpty {
                    Text(L10n.s("template.empty", "暂无模板")).foregroundStyle(.secondary)
                }
                ForEach(templates) { tpl in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tpl.name).font(.body.weight(.medium))
                        HStack(spacing: 8) {
                            Text(tpl.createdAt.formatted(date: .abbreviated, time: .shortened))
                            Text("·")
                            Text(L10n.formatOr("template.pages_count", "{} 页数据", ["\(tpl.pages.count)"]))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        pendingApply = tpl
                        showApplyConfirm = true
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            TemplateStore.delete(tpl)
                            reload()
                        } label: {
                            Label(L10n.s("common.delete", "删除"), systemImage: "trash")
                        }
                        Button {
                            apply(tpl)
                        } label: {
                            Label(L10n.s("template.apply", "应用"), systemImage: "arrow.down.doc")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button {
                            apply(tpl)
                        } label: {
                            Label(L10n.s("template.apply", "应用"), systemImage: "arrow.down.doc")
                        }
                        ShareLink(item: TemplateStore.url(for: tpl.fileName)) {
                            Label(L10n.s("template.share", "导出/分享"), systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            TemplateStore.delete(tpl)
                            reload()
                        } label: {
                            Label(L10n.s("common.delete", "删除"), systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text(L10n.s("template.list", "已保存模板"))
            }
        }
        .navigationTitle(L10n.s("tabs.template", "模板"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .alert(L10n.s("template.save_title", "保存模板"), isPresented: $showSaveAlert) {
            TextField(L10n.s("template.name", "模板名称"), text: $newName)
            Button(L10n.s("common.cancel", "取消"), role: .cancel) {}
            Button(L10n.s("common.save", "保存")) {
                save(name: newName)
            }
        } message: {
            Text(L10n.formatOr("template.save_desc", "将保存当前已读取的 {} 页数据", ["\(controller.store.pages.count)"]))
        }
        .alert(L10n.s("template.apply_title", "应用模板"), isPresented: $showApplyConfirm) {
            Button(L10n.s("common.cancel", "取消"), role: .cancel) { pendingApply = nil }
            Button(L10n.s("template.apply", "应用")) {
                if let tpl = pendingApply { apply(tpl) }
                pendingApply = nil
            }
        } message: {
            if let tpl = pendingApply {
                Text(L10n.formatOr("template.apply_desc", "将用模板“{}”覆盖当前缓存数据，并标记为待写入。", [tpl.name]))
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    if TemplateStore.importFile(from: url) != nil {
                        reload()
                        app.alertMessage = L10n.s("template.import_ok", "模板导入成功")
                    } else {
                        app.alertMessage = L10n.s("template.import_failed", "模板文件格式不正确")
                    }
                }
            case .failure(let err):
                app.alertMessage = err.localizedDescription
            }
        }
    }

    private func reload() {
        templates = TemplateStore.list()
    }

    private func defaultName() -> String {
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmm"
        return "UV-K10Pro-\(f.string(from: Date()))"
    }

    private func save(name: String) {
        do {
            _ = try TemplateStore.save(name: name, store: controller.store)
            reload()
            app.alertMessage = L10n.s("template.saved", "模板已保存")
        } catch {
            app.alertMessage = error.localizedDescription
        }
    }

    private func apply(_ tpl: RadioTemplate) {
        let n = TemplateStore.apply(tpl, to: controller.store)
        controller.addLog("应用模板 \(tpl.name)，载入 \(n) 页")
        app.alertMessage = L10n.formatOr("template.applied", "已载入 {} 页数据，请到设备页点击“写入修改”写入对讲机", ["\(n)"])
    }
}
