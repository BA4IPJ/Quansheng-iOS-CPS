import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var app: AppModel

    static var versionText: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }
    @DefaultsValue("app.theme") private var theme: String = "system"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(L10n.s("settings.language", "语言"), selection: Binding(
                        get: { L10n.preference },
                        set: { newValue in
                            L10n.preference = newValue
                            app.languageRevision &+= 1
                        }
                    )) {
                        Text(L10n.s("settings.system", "系统")).tag("system")
                        Text(L10n.s("settings.zh", "中文")).tag("zh")
                        Text(L10n.s("settings.en", "英文")).tag("en")
                    }
                    Picker(L10n.s("settings.theme_mode", "主题"), selection: Binding(
                        get: { theme },
                        set: { newValue in
                            theme = newValue
                            app.themeSetting = newValue
                        }
                    )) {
                        Text(L10n.s("settings.system", "系统")).tag("system")
                        Text(L10n.s("settings.light", "浅色")).tag("light")
                        Text(L10n.s("settings.dark", "深色")).tag("dark")
                    }
                } header: {
                    Text(L10n.s("settings.appearance", "外观"))
                }

                Section {
                    NavigationLink {
                        ProductView()
                    } label: {
                        Label(L10n.s("product.page_title", "产品"), systemImage: "shippingbox")
                    }
                    NavigationLink {
                        TemplatesView()
                    } label: {
                        Label(L10n.s("tabs.template", "模板"), systemImage: "doc.on.doc")
                    }
                    NavigationLink {
                        LogsView()
                    } label: {
                        Label(L10n.s("settings.io_log_entry", "读写失败日志"), systemImage: "doc.text.magnifyingglass")
                    }
                    Button(role: .destructive) {
                        app.controller.store.clearAll()
                        app.controller.resetSession()
                    } label: {
                        Label(L10n.s("settings.clear_cache", "清空本地缓存数据"), systemImage: "trash")
                    }
                } header: {
                    Text(L10n.s("settings.device_data", "设备数据"))
                }

                Section {
                    LabeledContent(L10n.s("settings.version", "版本"), value: Self.versionText)
                    LabeledContent(L10n.s("device.model", "型号"), value: "UV-K10 Pro (K8)")
                    LabeledContent(L10n.s("settings.reference", "参考"), value: L10n.s("settings.reference_value", "泉盛安卓版 1.2.0 (40)"))
                    Link(destination: URL(string: "https://qsfj.com/support/downloads/11145")!) {
                        Label(L10n.s("settings.official_site", "泉盛官网支持页"), systemImage: "safari")
                    }
                    NavigationLink {
                        PrivacyView()
                    } label: {
                        Label(L10n.s("settings.privacy", "隐私政策"), systemImage: "hand.raised")
                    }
                } header: {
                    Text(L10n.s("settings.about", "关于"))
                } footer: {
                    Text(L10n.s("settings.about_footer", "本应用为泉盛 UV-K10 Pro 提供蓝牙写频、参数设置、GPS 定位同步与 APRS 短信功能。"))
                        .font(.caption)
                }
            }
            .navigationTitle(L10n.s("settings.page_title", "设置"))
        }
    }
}

// MARK: - 产品页

struct ProductView: View {
    @EnvironmentObject private var app: AppModel

    private var productImage: UIImage? {
        guard let url = Bundle.main.url(forResource: "zh", withExtension: "png", subdirectory: "products/UV-K10%20Pro") else {
            // 同步文件夹资源可能被扁平化，退回到直接查找
            if let flat = Bundle.main.url(forResource: "zh", withExtension: "png") {
                return UIImage(contentsOfFile: flat.path)
            }
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }

    private var iconImage: UIImage? {
        if let url = Bundle.main.url(forResource: "icon", withExtension: "png", subdirectory: "products/UV-K10%20Pro") {
            return UIImage(contentsOfFile: url.path)
        }
        if let flat = Bundle.main.url(forResource: "icon", withExtension: "png") {
            return UIImage(contentsOfFile: flat.path)
        }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    if let iconImage {
                        Image(uiImage: iconImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("QUANSHENG UV-K10 Pro").font(.title3.bold())
                        Text(L10n.s("product.subtitle", "多段接收 · 蓝牙写频 · GPS/APRS 对讲机"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)

                if let productImage {
                    Image(uiImage: productImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.s("product.features_title", "主要功能")).font(.headline)
                    ForEach(L10n.s("product.features", "999 个信道存储\n双频段发射：144-148MHz / 430-440MHz，最大 5W\n支持蓝牙 BLE 写频与参数设置\n内置 GPS 定位，支持 APRS 位置信标与短信\nSi4732 多波段接收：FM / AM / LW / MW / SW / SSB\n支持开机 Logo、开机图片定制").components(separatedBy: "\n"), id: \.self) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                            Text(line).font(.subheadline)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))

                Link(destination: URL(string: "https://qsfj.com/support/downloads/11145")!) {
                    Label(L10n.s("product.visit_official", "访问官网产品页"), systemImage: "safari")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .navigationTitle(L10n.s("product.page_title", "产品"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 隐私政策

struct PrivacyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.s("settings.privacy", "隐私政策")).font(.title2.bold())
                Text(L10n.s("privacy.updated", "更新日期：2027 年 1 月 1 日")).font(.caption).foregroundStyle(.secondary)
                ForEach(Array(privacySections.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.0).font(.headline)
                        Text(item.1).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle(L10n.s("settings.privacy", "隐私政策"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var privacySections: [(String, String)] {
        [
            (L10n.s("privacy_sec.ble_title", "蓝牙权限"), L10n.s("privacy_sec.ble_body", "本应用使用蓝牙低功耗（BLE）连接泉盛对讲机，用于读取/写入信道与参数、握手认证及发送 APRS 数据。扫描结果仅保存在本机，不会上传。")),
            (L10n.s("privacy_sec.location_title", "定位权限"), L10n.s("privacy_sec.location_body", "当您启动“定位同步”时，本应用会获取设备位置并编码为 APRS 位置信标通过蓝牙发送给对讲机；支持后台持续定位以保持同步。位置信息不会上传到任何服务器，也不会用于广告。")),
            (L10n.s("privacy_sec.local_title", "本地数据"), L10n.s("privacy_sec.local_body", "您保存的模板、日志均存储在本机应用沙盒内，您可随时在设置中清空或删除。")),
            (L10n.s("privacy_sec.third_title", "第三方"), L10n.s("privacy_sec.third_body", "本应用不集成第三方统计、广告或推送 SDK，不会向第三方共享您的个人信息。")),
            (L10n.s("privacy_sec.contact_title", "联系与权限管理"), L10n.s("privacy_sec.contact_body", "您可随时在系统“设置 > 隐私与安全性”中收回蓝牙或定位权限。"))
        ]
    }
}
