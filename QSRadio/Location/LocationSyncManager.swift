import Foundation
import CoreLocation
import Combine
import UIKit

/// 定位同步管理器：持续获取定位，按设定间隔把 GPS 位置发送到对讲机
final class LocationSyncManager: NSObject, ObservableObject {
    @Published var isSyncing = false
    @Published var lastLocation: CLLocation?
    @Published var lastSentAt: Date?
    @Published var sentCount = 0
    @Published var lastError: String?
    @Published var authStatus: CLAuthorizationStatus = .notDetermined
    @Published var interval: TimeInterval {
        didSet {
            let v = max(5, min(3600, interval))
            if v != interval { interval = v }
            UserDefaults.standard.set(interval, forKey: "location.interval")
        }
    }

    /// 发送处理闭包，由 App 注入（通过 BLE 发送 K8 定位上报）
    var sendHandler: ((Double, Double) async throws -> Void)?

    private let manager = CLLocationManager()
    private var loopTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var consecutiveFailures = 0

    override init() {
        let saved = UserDefaults.standard.double(forKey: "location.interval")
        self.interval = saved > 0 ? saved : 30
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        authStatus = manager.authorizationStatus
    }

    var hasPermission: Bool {
        authStatus == .authorizedWhenInUse || authStatus == .authorizedAlways
    }

    var isLocationServiceEnabled: Bool { CLLocationManager.locationServicesEnabled() }

    /// 请求权限
    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    /// 开始同步；返回是否成功启动
    @discardableResult
    func start() -> Bool {
        guard !isSyncing else { return true }
        lastError = nil
        if !isLocationServiceEnabled {
            lastError = L10n.s("location_sync.location_service_disabled", "请先开启系统定位服务")
            return false
        }
        switch authStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
            return false
        case .denied, .restricted:
            lastError = L10n.s("location_sync.permission_denied", "定位权限未授予，无法启动")
            return false
        default:
            break
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.startUpdatingLocation()
        isSyncing = true
        consecutiveFailures = 0
        startLoop()
        return true
    }

    func stop() {
        guard isSyncing else { return }
        isSyncing = false
        loopTask?.cancel()
        loopTask = nil
        manager.stopUpdatingLocation()
        endBackgroundTask()
    }

    private func startLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let ok = await self.sendOnceIfPossible()
                if !ok {
                    self.consecutiveFailures += 1
                } else {
                    self.consecutiveFailures = 0
                }
                let sleepSec = UInt64(max(5, self.interval) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepSec)
            }
        }
        beginBackgroundTask()
    }

    @discardableResult
    private func sendOnceIfPossible() async -> Bool {
        guard isSyncing, let loc = lastLocation else { return false }
        guard let handler = sendHandler else { return false }
        do {
            _ = try await handler(loc.coordinate.latitude, loc.coordinate.longitude)
            await MainActor.run {
                self.sentCount += 1
                self.lastSentAt = Date()
                self.lastError = nil
            }
            return true
        } catch {
            await MainActor.run {
                self.lastError = error.localizedDescription
            }
            return false
        }
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "K8LocationSync") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}

extension LocationSyncManager: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authStatus = manager.authorizationStatus
        if authStatus == .authorizedWhenInUse || authStatus == .authorizedAlways {
            if isSyncing {
                manager.allowsBackgroundLocationUpdates = true
                manager.startUpdatingLocation()
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let loc = locations.last {
            lastLocation = loc
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        lastError = error.localizedDescription
    }
}
