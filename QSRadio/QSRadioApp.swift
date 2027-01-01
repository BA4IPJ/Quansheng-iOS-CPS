import SwiftUI
import Combine

final class AppModel: ObservableObject {
    let schema: RadioSchema
    let controller: RadioController
    let location = LocationSyncManager()
    @Published var alertMessage: String? = nil
    @Published var languageRevision = 0
    @Published var selectedTab: Int = 0
    @Published var themeSetting: String = UserDefaults.standard.string(forKey: "app.theme") ?? "system"

    /// 视图只观察 AppModel；把 controller / radio / location 的状态变化转发出去，
    /// 否则扫描、连接、握手、读写进度等 @Published 更新不会刷新界面（需切换 Tab 才看到）。
    private var cancellables: Set<AnyCancellable> = []

    init() {
        let s = RadioModels.loadSchema(model: "K8") ?? RadioSchema(empty: true)
        self.schema = s
        self.controller = RadioController(schema: s)
        self.location.sendHandler = { [weak controller] lat, lon in
            guard let controller else { throw RadioError.notConnected }
            try await controller.sendLocation(latitude: lat, longitude: lon)
        }
        for publisher in [controller.objectWillChange, controller.store.objectWillChange,
                          controller.radio.objectWillChange, location.objectWillChange] {
            publisher
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
                .store(in: &cancellables)
        }
        if let t = ProcessInfo.processInfo.environment["QS_TAB"], let v = Int(t) {
            selectedTab = v
        }
    }
}

@main
struct QSRadioApp: App {
    @StateObject private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .preferredColorScheme(nil)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var app: AppModel

    var body: some View {
        TabView(selection: $app.selectedTab) {
            DeviceView()
                .tabItem { Label(L10n.s("tabs.device", "设备"), systemImage: "antenna.radiowaves.left.and.right") }
                .tag(0)
            LocationSyncView()
                .tabItem { Label(L10n.s("tabs.location", "定位同步"), systemImage: "location.circle") }
                .tag(1)
            AprsMessageView()
                .tabItem { Label(L10n.s("tabs.aprs", "APRS 短信"), systemImage: "message.circle") }
                .tag(2)
            SettingsView()
                .tabItem { Label(L10n.s("tabs.settings", "设置"), systemImage: "gearshape") }
                .tag(3)
        }
        .id(app.languageRevision)
        .preferredColorScheme(app.themeSetting == "light" ? .light : (app.themeSetting == "dark" ? .dark : nil))
        .appErrorAlert()
        .overlay { ProgressOverlay() }
        .tint(.accentColor)
    }
}
