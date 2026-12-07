import Foundation
import Combine
import UIKit

/// 极空 BMS 视图状态管理器：
/// - 管理 BLE 连接状态机、实时遥测与本地离线快照缓存（冷启动 0ms 瞬显）；
/// - 维护多台保护板历史与自定义别名；
/// - 采集最近 60 秒功率/电流曲线样本；
/// - 提供屏幕常亮与原生触觉反馈。
@MainActor
final class BmsViewModel: ObservableObject {
    @Published var data: BmsData?
    @Published var isLiveData: Bool = false
    @Published var connectionState: BleManager.ConnectionState = .disconnected
    @Published var devices: [BleManager.Device] = []
    @Published var savedDevices: [SavedDevice] = []
    @Published var deviceInfo: DeviceInfo?
    @Published var diagnosticText: String = ""
    @Published var lastConnectTiming: String = ""
    @Published var powerHistory: [PowerSample] = []

    @Published var fullRangeKm: Double
    @Published var password: String
    @Published var requirePasswordCheck: Bool
    @Published var scanAllDevices: Bool
    @Published var keepScreenOn: Bool

    let ble = BleManager()
    let tripManager = TripManager()

    private let defaults = UserDefaults.standard
    private var cancellables = Set<AnyCancellable>()
    private var lastCacheSaveAt = Date.distantPast
    private var lastSampleAt = Date.distantPast
    private var lastAlarmMask: UInt32 = 0

    private enum Keys {
        static let fullRangeKm = "fullRangeKm"
        static let password = "blePassword"
        static let requirePasswordCheck = "requirePasswordCheck"
        static let scanAllDevices = "scanAllDevices"
        static let keepScreenOn = "keepScreenOn"
        static let cachedBmsData = "cachedBmsData_v2"
        static let savedDevices = "savedDevices_v1"
    }

    init() {
        let savedRange = defaults.double(forKey: Keys.fullRangeKm)
        fullRangeKm = savedRange > 0 ? savedRange : 100
        password = defaults.string(forKey: Keys.password) ?? "1234"
        requirePasswordCheck = defaults.bool(forKey: Keys.requirePasswordCheck)
        scanAllDevices = defaults.bool(forKey: Keys.scanAllDevices)
        keepScreenOn = defaults.bool(forKey: Keys.keepScreenOn)

        ble.password = password
        ble.requirePasswordCheck = requirePasswordCheck
        ble.scanAllDevices = scanAllDevices

        loadCachedData()
        loadSavedDevices()
        applyKeepScreenOn()
        bindBleCallbacks()
        bindTripManager()
    }

    // MARK: - 派生状态

    var currentDeviceTitle: String {
        if let lastId = ble.lastDeviceId,
           let saved = savedDevices.first(where: { $0.id == lastId }) {
            return saved.displayName
        }
        switch connectionState {
        case .connecting(let n), .connected(let n), .streaming(let n), .reconnecting(let n):
            return n
        default:
            return "极空BMS"
        }
    }

    var isStreaming: Bool {
        if case .streaming = connectionState { return true }
        return false
    }

    var isScanning: Bool {
        connectionState == .scanning
    }

    var isAuthFailed: Bool {
        if case .authFailed = connectionState { return true }
        return false
    }

    var statusShortText: String {
        switch connectionState {
        case .streaming: return "实时"
        case .connected: return "握手"
        case .connecting: return "连接"
        case .reconnecting: return "重连"
        case .scanning: return "扫描"
        case .authFailed: return "密码错"
        case .bluetoothUnavailable: return "无蓝牙"
        case .failed: return "失败"
        case .disconnected: return data != nil ? "离线" : "未连"
        }
    }

    var statusDetailText: String {
        switch connectionState {
        case .bluetoothUnavailable(let msg): return msg
        case .disconnected: return "点击扫描或选择已保存设备连接"
        case .scanning: return "正在搜索附近的极空保护板…"
        case .connecting(let name): return "正在连接 \(name)…"
        case .connected(let name): return "已连接 \(name)，正在读取首帧…"
        case .streaming(let name): return "已连接 \(name)"
        case .reconnecting(let name): return "连接中断，正在重连 \(name)…"
        case .authFailed(let msg): return msg
        case .failed(let msg): return msg
        }
    }

    func rangeKm(for d: BmsData) -> Double {
        rangeEstimate(for: d).rangeKm
    }

    func rangeEstimate(for d: BmsData) -> RangeEstimate {
        tripManager.estimateRange(for: d, fallbackFullRangeKm: fullRangeKm)
    }

    func startTrip() {
        tripManager.startTrip(currentData: data)
        triggerImpact(.medium)
    }

    func stopTrip() {
        _ = tripManager.stopTrip()
        triggerNotification(.success)
    }

    func lastUpdateRelativeText(for d: BmsData) -> String {
        let elapsed = Date().timeIntervalSince(d.timestamp)
        if elapsed < 5 { return "刚刚更新" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_Hans")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: d.timestamp, relativeTo: Date()) + "更新"
    }

    // MARK: - 连接动作

    func startScan() {
        ble.scanAllDevices = scanAllDevices
        ble.startScan()
    }

    func stopScan() {
        ble.stopScan()
    }

    func connect(_ id: String, name: String? = nil) {
        ble.password = password
        ble.requirePasswordCheck = requirePasswordCheck
        let savedName = savedDevices.first(where: { $0.id == id })?.displayName
        ble.connect(id, fallbackName: name ?? savedName)
    }

    func reconnectLast() {
        let savedName = savedDevices.first(where: { $0.id == ble.lastDeviceId })?.displayName
        if !ble.autoConnectLastDevice(savedName: savedName, ignoreManualDisconnect: true) {
            startScan()
        }
    }

    /// 彻底修复旧版「点断开界面锁死」Bug：立即标记为非实时态，保留离线快照可供查阅
    func disconnect() {
        ble.disconnect(userInitiated: true)
        isLiveData = false
        powerHistory.removeAll()
        triggerImpact(.light)
    }

    func retryPasswordAuth() {
        ble.password = password
        ble.retryPasswordAuth()
    }

    func requestDeviceInfo() {
        ble.requestDeviceInfo()
    }

    func handleScenePhase(isActive: Bool) {
        if isActive {
            let savedName = savedDevices.first(where: { $0.id == ble.lastDeviceId })?.displayName
            ble.handleBecomeActive(savedName: savedName)
        } else {
            ble.handleEnterBackground()
        }
    }

    // MARK: - 设备记录管理

    func renameSavedDevice(id: String, alias: String) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        savedDevices[idx].alias = trimmed.isEmpty ? nil : trimmed
        persistSavedDevices()
    }

    func removeSavedDevice(id: String) {
        savedDevices.removeAll { $0.id == id }
        if ble.lastDeviceId == id {
            ble.lastDeviceId = savedDevices.first?.id
        }
        persistSavedDevices()
    }

    func clearCachedData() {
        data = nil
        isLiveData = false
        powerHistory.removeAll()
        defaults.removeObject(forKey: Keys.cachedBmsData)
    }

    // MARK: - 偏好设置

    func setFullRange(_ km: Double) {
        let v = min(max(km, 1), 2000)
        fullRangeKm = v
        defaults.set(v, forKey: Keys.fullRangeKm)
    }

    func setPassword(_ p: String) {
        password = p
        ble.password = p
        defaults.set(p, forKey: Keys.password)
    }

    func setRequirePasswordCheck(_ enabled: Bool) {
        requirePasswordCheck = enabled
        ble.requirePasswordCheck = enabled
        defaults.set(enabled, forKey: Keys.requirePasswordCheck)
    }

    func setScanAllDevices(_ enabled: Bool) {
        scanAllDevices = enabled
        ble.scanAllDevices = enabled
        defaults.set(enabled, forKey: Keys.scanAllDevices)
    }

    func toggleKeepScreenOn() {
        setKeepScreenOn(!keepScreenOn)
        triggerImpact(.light)
    }

    func setKeepScreenOn(_ enabled: Bool) {
        keepScreenOn = enabled
        defaults.set(enabled, forKey: Keys.keepScreenOn)
        applyKeepScreenOn()
    }

    // MARK: - 内部绑定与缓存

    private func bindBleCallbacks() {
        ble.onStateChange = { [weak self] newState in
            guard let self = self else { return }
            let prev = self.connectionState
            self.connectionState = newState
            switch newState {
            case .streaming:
                self.isLiveData = true
                if !prev.isConnectedLike {
                    self.triggerNotification(.success)
                }
            case .disconnected, .reconnecting, .failed, .bluetoothUnavailable, .authFailed:
                self.isLiveData = false
                if case .authFailed = newState {
                    self.triggerNotification(.error)
                }
            default:
                break
            }
        }

        ble.onDevices = { [weak self] list in
            self?.devices = list
        }

        ble.onDeviceInfo = { [weak self] info in
            self?.deviceInfo = info
        }

        ble.onDiagnostic = { [weak self] msg in
            self?.diagnosticText = msg
        }

        ble.onTiming = { [weak self] timing in
            self?.lastConnectTiming = timing
        }

        ble.onConnectedDevice = { [weak self] id, name in
            self?.upsertSavedDevice(id: id, bleName: name)
        }

        ble.onData = { [weak self] newData in
            guard let self = self else { return }
            self.data = newData
            self.isLiveData = true
            self.tripManager.ingestBmsData(newData)
            self.appendPowerSampleIfNeeded(newData)
            self.persistCachedDataIfNeeded(newData)

            // 新增保护告警时触发警告震动提醒
            if newData.alarmBitmask != 0 && newData.alarmBitmask != self.lastAlarmMask {
                self.triggerNotification(.warning)
            }
            self.lastAlarmMask = newData.alarmBitmask
        }
    }

    private func bindTripManager() {
        tripManager.onRecordingChange = { [weak self] recording in
            self?.ble.keepAliveInBackground = recording
        }
        tripManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func appendPowerSampleIfNeeded(_ d: BmsData) {
        let now = Date()
        guard now.timeIntervalSince(lastSampleAt) >= 0.9 else { return }
        lastSampleAt = now
        powerHistory.append(PowerSample(time: now, powerW: d.powerW, currentA: d.current))
        // 保留最近 60 个点（约 1 分钟波形）
        if powerHistory.count > 60 {
            powerHistory.removeFirst(powerHistory.count - 60)
        }
    }

    private func upsertSavedDevice(id: String, bleName: String) {
        if let idx = savedDevices.firstIndex(where: { $0.id == id }) {
            savedDevices[idx].bleName = bleName
            savedDevices[idx].lastConnectedAt = Date()
        } else {
            savedDevices.insert(
                SavedDevice(id: id, bleName: bleName, alias: nil, lastConnectedAt: Date()),
                at: 0
            )
        }
        savedDevices.sort { $0.lastConnectedAt > $1.lastConnectedAt }
        persistSavedDevices()
    }

    private func loadCachedData() {
        guard let raw = defaults.data(forKey: Keys.cachedBmsData),
              let decoded = try? JSONDecoder().decode(BmsData.self, from: raw) else { return }
        data = decoded
        isLiveData = false
    }

    private func persistCachedDataIfNeeded(_ d: BmsData) {
        let now = Date()
        guard now.timeIntervalSince(lastCacheSaveAt) >= 3.0 else { return }
        lastCacheSaveAt = now
        if let encoded = try? JSONEncoder().encode(d) {
            defaults.set(encoded, forKey: Keys.cachedBmsData)
        }
    }

    private func loadSavedDevices() {
        guard let raw = defaults.data(forKey: Keys.savedDevices),
              let list = try? JSONDecoder().decode([SavedDevice].self, from: raw) else { return }
        savedDevices = list
    }

    private func persistSavedDevices() {
        if let encoded = try? JSONEncoder().encode(savedDevices) {
            defaults.set(encoded, forKey: Keys.savedDevices)
        }
    }

    private func applyKeepScreenOn() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenOn
    }

    private func triggerImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.impactOccurred()
    }

    private func triggerNotification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let gen = UINotificationFeedbackGenerator()
        gen.notificationOccurred(type)
    }
}
