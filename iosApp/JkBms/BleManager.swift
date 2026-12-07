import Foundation
import CoreBluetooth

/// 极空 BMS BLE 连接管理器（速度与稳定性优化版）：
/// 1. 冷启动优先 retrieveConnectedPeripherals → retrievePeripherals，并带 4s 连接超时自动降级；
/// 2. 默认按 0xFFE0 精准扫描，按信号强度排序；支持兜底全量扫描；
/// 3. 定向发现 0xFFE1，开启通知后直接发 0x96 秒出首帧，不再被 0x97 串行卡住或触发蜂鸣；
/// 4. 滑动帧头搜索 + CRC 累加和校验，握手阶段 800ms 快速补发防首包丢失；
/// 5. 切入后台 15s 自动释放保护板单连接通道，切回前台自动秒连。
final class BleManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
        let rssi: Int
        let hasJkService: Bool
    }

    enum ConnectionState: Equatable {
        case bluetoothUnavailable(String)
        case disconnected
        case scanning
        case connecting(String)
        case connected(String)
        case streaming(String)
        case reconnecting(String)
        case authFailed(String)
        case failed(String)

        var isConnectedLike: Bool {
            switch self {
            case .connected, .streaming: return true
            default: return false
            }
        }

        var isBusy: Bool {
            switch self {
            case .scanning, .connecting, .reconnecting: return true
            default: return false
            }
        }
    }

    static let serviceUUID = CBUUID(string: "FFE0")
    static let charUUID = CBUUID(string: "FFE1")

    var onStateChange: ((ConnectionState) -> Void)?
    var onData: ((BmsData) -> Void)?
    var onDeviceInfo: ((DeviceInfo) -> Void)?
    var onDevices: (([Device]) -> Void)?
    var onConnectedDevice: ((String, String) -> Void)?

    /// 是否在读取实时数据前强制通过 0x97 校验密码（默认关闭以实现免蜂鸣秒连）
    var requirePasswordCheck: Bool = false
    var password: String = "1234"
    /// 是否扫描所有蓝牙设备（关闭时仅扫描广播 0xFFE0 的极空保护板，速度最快）
    var scanAllDevices: Bool = false

    private(set) var state: ConnectionState = .disconnected {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var ioChar: CBCharacteristic?
    private var buffer: [UInt8] = []
    private var frameCounter: UInt8 = 0
    private var authenticated = true
    private var receivedFirstDataFrame = false
    private var deviceInfoRequested = false
    private var legacy24S = false
    private var latestDeviceInfo: DeviceInfo?

    private var found: [String: Device] = [:]
    private var peripherals: [String: CBPeripheral] = [:]

    private var targetDeviceId: String?
    private var targetDeviceName: String = "极空BMS"
    private var manualDisconnect = false
    private var backgroundReleased = false

    private var scanTimeoutWork: DispatchWorkItem?
    private var connectTimeoutWork: DispatchWorkItem?
    private var reconnectWork: DispatchWorkItem?
    private var backgroundDisconnectWork: DispatchWorkItem?
    private var handshakeRetryTimer: Timer?
    private var handshakeRetries = 0
    private var watchdogTimer: Timer?
    private var lastDataAt = Date()
    private var missedWatchdogTicks = 0

    var lastDeviceId: String? {
        get { UserDefaults.standard.string(forKey: "lastDeviceId") }
        set { UserDefaults.standard.set(newValue, forKey: "lastDeviceId") }
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 扫描 / 连接控制

    func startScan() {
        guard central.state == .poweredOn else {
            state = .bluetoothUnavailable(bluetoothStateText(central.state))
            return
        }
        cancelScanTimeout()
        reconnectWork?.cancel()
        found.removeAll()
        onDevices?([])
        state = .scanning

        let services: [CBUUID]? = scanAllDevices ? nil : [Self.serviceUUID]
        central.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.central.stopScan()
            if self.state == .scanning {
                self.state = self.peripheral?.state == .connected
                    ? (self.receivedFirstDataFrame ? .streaming(self.targetDeviceName) : .connected(self.targetDeviceName))
                    : .disconnected
            }
        }
        scanTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    func stopScan() {
        cancelScanTimeout()
        if central.isScanning {
            central.stopScan()
        }
        if state == .scanning {
            state = .disconnected
        }
    }

    func connect(_ id: String, fallbackName: String? = nil) {
        guard central.state == .poweredOn else {
            state = .bluetoothUnavailable(bluetoothStateText(central.state))
            return
        }
        stopScan()
        reconnectWork?.cancel()
        backgroundDisconnectWork?.cancel()
        manualDisconnect = false
        backgroundReleased = false

        let target: CBPeripheral?
        if let cached = peripherals[id] {
            target = cached
        } else if let uuid = UUID(uuidString: id),
                  let retrieved = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripherals[id] = retrieved
            target = retrieved
        } else {
            target = nil
        }

        guard let p = target else {
            state = .failed("未在附近找到该设备，请先扫描")
            return
        }

        // 若正在连着其它外设先优雅断开
        if let current = peripheral, current.identifier != p.identifier {
            central.cancelPeripheralConnection(current)
        }

        targetDeviceId = id
        targetDeviceName = fallbackName ?? found[id]?.name ?? p.name ?? "极空BMS"
        lastDeviceId = id
        beginConnect(p, isReconnect: false)
    }

    /// 尝试快速直连上次绑定设备（先检查系统已连接，再按 UUID 直连）
    /// - Parameter ignoreManualDisconnect: 用户主动点「重连」时传 true，解除手动断开锁
    @discardableResult
    func autoConnectLastDevice(savedName: String? = nil, ignoreManualDisconnect: Bool = false) -> Bool {
        guard central.state == .poweredOn else { return false }
        if ignoreManualDisconnect {
            manualDisconnect = false
            backgroundReleased = false
        }
        guard !manualDisconnect else { return false }
        guard peripheral == nil || peripheral?.state == .disconnected else { return true }

        // 1) 优先接管系统已连接的 0xFFE0 外设（毫秒级）
        let connectedList = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let lastId = lastDeviceId,
           let matched = connectedList.first(where: { $0.identifier.uuidString == lastId }) {
            targetDeviceId = lastId
            targetDeviceName = savedName ?? matched.name ?? "极空BMS"
            peripherals[lastId] = matched
            beginConnect(matched, isReconnect: true)
            return true
        }

        // 2) 通过 UUID 缓存直接重连
        if let lastId = lastDeviceId,
           let uuid = UUID(uuidString: lastId),
           let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            targetDeviceId = lastId
            targetDeviceName = savedName ?? p.name ?? "极空BMS"
            peripherals[lastId] = p
            beginConnect(p, isReconnect: true)
            return true
        }
        return false
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            manualDisconnect = true
        } else {
            backgroundReleased = true
        }
        stopTimers()
        cancelScanTimeout()
        connectTimeoutWork?.cancel()
        reconnectWork?.cancel()
        backgroundDisconnectWork?.cancel()
        if central.isScanning { central.stopScan() }

        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        ioChar = nil
        buffer.removeAll()
        receivedFirstDataFrame = false
        deviceInfoRequested = false
        state = .disconnected
    }

    /// 密码校验失败后，用户修改密码后直接原链路重验，无需重新扫描连接
    func retryPasswordAuth() {
        guard let info = latestDeviceInfo else {
            sendCommand(0x97, preferWithResponse: true)
            return
        }
        evaluatePassword(info)
    }

    // MARK: - App 前后台生命周期

    func handleEnterBackground() {
        backgroundDisconnectWork?.cancel()
        // 退到后台 15 秒后释放保护板单连接蓝牙通道，省电且不霸占保护板
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.peripheral != nil {
                self.disconnect(userInitiated: false)
            }
        }
        backgroundDisconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: work)
    }

    func handleBecomeActive(savedName: String? = nil) {
        backgroundDisconnectWork?.cancel()
        backgroundReleased = false
        guard central.state == .poweredOn else { return }
        if !manualDisconnect && (peripheral == nil || peripheral?.state == .disconnected) {
            _ = autoConnectLastDevice(savedName: savedName)
        }
    }

    // MARK: - 内部连接流程

    private func beginConnect(_ p: CBPeripheral, isReconnect: Bool) {
        stopTimers()
        connectTimeoutWork?.cancel()
        buffer.removeAll()
        ioChar = nil
        receivedFirstDataFrame = false
        deviceInfoRequested = false
        latestDeviceInfo = nil
        authenticated = !requirePasswordCheck
        peripheral = p
        p.delegate = self

        state = isReconnect ? .reconnecting(targetDeviceName) : .connecting(targetDeviceName)
        central.connect(p, options: nil)

        // CoreBluetooth.connect 默认永不超时，显式加 4.5s 超时避免死等
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.peripheral?.identifier == p.identifier else { return }
            if p.state != .connected {
                self.central.cancelPeripheralConnection(p)
                self.peripheral = nil
                self.state = .failed("连接超时，请确认保护板在附近且未被其他软件占用")
            }
        }
        connectTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: timeout)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            if !autoConnectLastDevice() {
                // 首次使用且没有历史设备时，自动扫描一次减少操作步骤
                startScan()
            }
        } else {
            stopTimers()
            state = .bluetoothUnavailable(bluetoothStateText(c.state))
        }
    }

    func centralManager(
        _ c: CBCentralManager,
        didDiscover p: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (p.name?.isEmpty == false ? p.name : advName) ?? ""
        let advServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasJk = advServices.contains(Self.serviceUUID)

        // 若开启了全量扫描，过滤掉无名设备减少杂项
        guard !name.isEmpty || hasJk else { return }
        let displayName = name.isEmpty ? "未知 JK 设备" : name
        let rssiVal = RSSI.intValue == 127 ? -99 : RSSI.intValue

        let id = p.identifier.uuidString
        peripherals[id] = p
        found[id] = Device(id: id, name: displayName, rssi: rssiVal, hasJkService: hasJk)
        publishSortedDevices()
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        connectTimeoutWork?.cancel()
        if let name = p.name, !name.isEmpty {
            targetDeviceName = name
        }
        state = .connected(targetDeviceName)
        onConnectedDevice?(p.identifier.uuidString, targetDeviceName)
        // 定向发现 0xFFE0 服务
        p.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        connectTimeoutWork?.cancel()
        stopTimers()
        if !manualDisconnect {
            state = .failed("连接失败：\(error?.localizedDescription ?? "未知原因")")
            scheduleReconnect(delay: 2.0)
        } else {
            state = .disconnected
        }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        connectTimeoutWork?.cancel()
        stopTimers()
        ioChar = nil
        buffer.removeAll()
        receivedFirstDataFrame = false

        if manualDisconnect || backgroundReleased {
            state = .disconnected
            return
        }
        state = .reconnecting(targetDeviceName)
        scheduleReconnect(delay: 1.5)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let s = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            state = .failed("未发现极空服务 (0xFFE0)")
            return
        }
        // 定向只发现 0xFFE1，减少 GATT 往返延迟
        p.discoverCharacteristics([Self.charUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard error == nil, let chs = s.characteristics, !chs.isEmpty else {
            state = .failed("未找到数据特征 (0xFFE1)")
            return
        }
        let target = chs.first(where: { $0.uuid == Self.charUUID })
            ?? chs.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        guard let ch = target else {
            state = .failed("特征不支持通知读写")
            return
        }
        ioChar = ch
        p.setNotifyValue(true, for: ch)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == ioChar?.uuid else { return }
        if let e = error {
            state = .failed("开启通知失败：\(e.localizedDescription)")
            scheduleReconnect(delay: 1.5)
            return
        }
        guard ch.isNotifying else { return }

        // 极速路径：若无需密码门禁，直接发 0x96 秒拿实时数据（不触发 0x97 蜂鸣）
        if requirePasswordCheck {
            authenticated = false
            sendCommand(0x97, preferWithResponse: false)
        } else {
            authenticated = true
            sendCommand(0x96, preferWithResponse: false)
        }
        startHandshakeRetry()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard error == nil, let v = ch.value, !v.isEmpty else { return }
        onNotify([UInt8](v))
    }

    // MARK: - 滑动帧头搜索 + CRC 组帧

    private func onNotify(_ chunk: [UInt8]) {
        lastDataAt = Date()
        missedWatchdogTicks = 0
        buffer.append(contentsOf: chunk)

        // 在缓冲区内循环查找并切出完整 300 字节帧（兼容粘包与丢包恢复）
        while let headerIdx = findHeaderIndex(in: buffer) {
            if headerIdx > 0 {
                buffer.removeFirst(headerIdx)
            }
            guard buffer.count >= JkProtocol.frameSize else { break }

            let candidate = Array(buffer[0..<JkProtocol.frameSize])
            if JkProtocol.verifyChecksum(candidate) {
                buffer.removeFirst(JkProtocol.frameSize)
                handleValidFrame(candidate)
            } else {
                // CRC 失败：跳过这 4 字节伪帧头继续向后找，避免整包丢弃导致停更
                buffer.removeFirst(4)
            }
        }

        if buffer.count > 1024 {
            buffer.removeAll()
        }
    }

    private func findHeaderIndex(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) {
            if bytes[i] == 0x55 && bytes[i + 1] == 0xAA && bytes[i + 2] == 0xEB && bytes[i + 3] == 0x90 {
                return i
            }
        }
        return nil
    }

    private func handleValidFrame(_ frame: [UInt8]) {
        switch frame[4] {
        case 0x03: // 设备信息帧
            guard let info = JkProtocol.parseDeviceInfo(frame) else { return }
            latestDeviceInfo = info
            legacy24S = info.isLegacy24S
            onDeviceInfo?(info)
            if requirePasswordCheck && !authenticated {
                evaluatePassword(info)
            }

        case 0x02: // 实时电芯与状态帧
            guard authenticated else { return }
            if let data = JkProtocol.parseCellInfo(frame, legacy24S: legacy24S) {
                if !receivedFirstDataFrame {
                    receivedFirstDataFrame = true
                    stopHandshakeRetry()
                    startWatchdog()
                    state = .streaming(targetDeviceName)
                }
                onData?(data)
            }

        default:
            break
        }
    }

    private func evaluatePassword(_ info: DeviceInfo) {
        let typed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty && typed == info.passcode {
            authenticated = true
            sendCommand(0x96, preferWithResponse: false)
            startHandshakeRetry()
        } else {
            authenticated = false
            stopTimers()
            state = .authFailed("蓝牙密码不匹配，请在设置中核对后重试")
        }
    }

    // MARK: - 主动请求设备信息（按需，点击“设备信息”时才拉取，避免无谓蜂鸣）

    func requestDeviceInfo() {
        guard !deviceInfoRequested, peripheral?.state == .connected else { return }
        deviceInfoRequested = true
        sendCommand(0x97, preferWithResponse: false)
    }

    // MARK: - 写指令与快速重试 / 看门狗

    private func sendCommand(_ cmd: UInt8, preferWithResponse: Bool) {
        guard let p = peripheral, p.state == .connected, let ch = ioChar else { return }
        let frame = JkProtocol.requestFrame(cmd: cmd, counter: frameCounter)
        frameCounter = frameCounter &+ 1

        let writeType: CBCharacteristicWriteType
        if preferWithResponse && ch.properties.contains(.write) {
            writeType = .withResponse
        } else if ch.properties.contains(.writeWithoutResponse) {
            writeType = .withoutResponse
        } else {
            writeType = .withResponse
        }
        p.writeValue(frame, for: ch, type: writeType)
    }

    /// 握手阶段 800ms 快速重发，彻底解决首包丢失傻等 5 秒的问题
    private func startHandshakeRetry() {
        stopHandshakeRetry()
        handshakeRetries = 0
        handshakeRetryTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.receivedFirstDataFrame {
                self.stopHandshakeRetry()
                return
            }
            self.handshakeRetries += 1
            if self.handshakeRetries <= 3 {
                // 第 2 次重试切换 .withResponse 兼容部分严格固件
                let cmd: UInt8 = (self.requirePasswordCheck && !self.authenticated) ? 0x97 : 0x96
                self.sendCommand(cmd, preferWithResponse: self.handshakeRetries >= 2)
            } else {
                self.stopHandshakeRetry()
                self.startWatchdog()
            }
        }
    }

    private func stopHandshakeRetry() {
        handshakeRetryTimer?.invalidate()
        handshakeRetryTimer = nil
    }

    /// 稳定流看门狗：3s 无数据补发 0x96；连续 3 次（9s）无响应主动轻重连
    private func startWatchdog() {
        watchdogTimer?.invalidate()
        lastDataAt = Date()
        missedWatchdogTicks = 0
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, let p = self.peripheral, p.state == .connected else { return }
            if Date().timeIntervalSince(self.lastDataAt) > 3.0 {
                self.missedWatchdogTicks += 1
                if self.missedWatchdogTicks >= 3 {
                    self.missedWatchdogTicks = 0
                    self.state = .reconnecting(self.targetDeviceName)
                    self.central.cancelPeripheralConnection(p)
                } else {
                    self.sendCommand(0x96, preferWithResponse: false)
                    self.lastDataAt = Date()
                }
            }
        }
    }

    private func stopTimers() {
        stopHandshakeRetry()
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func cancelScanTimeout() {
        scanTimeoutWork?.cancel()
        scanTimeoutWork = nil
    }

    private func scheduleReconnect(delay: TimeInterval) {
        reconnectWork?.cancel()
        guard !manualDisconnect, let id = targetDeviceId else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.manualDisconnect, self.central.state == .poweredOn else { return }
            if let p = self.peripherals[id] ?? UUID(uuidString: id).flatMap({ self.central.retrievePeripherals(withIdentifiers: [$0]).first }) {
                self.beginConnect(p, isReconnect: true)
            }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func publishSortedDevices() {
        let lastId = lastDeviceId
        let sorted = found.values.sorted { a, b in
            if a.id == lastId { return true }
            if b.id == lastId { return false }
            if a.hasJkService != b.hasJkService { return a.hasJkService }
            return a.rssi > b.rssi
        }
        onDevices?(sorted)
    }

    private func bluetoothStateText(_ s: CBManagerState) -> String {
        switch s {
        case .unauthorized: return "未授予蓝牙权限，请在系统设置中开启"
        case .poweredOff: return "系统蓝牙已关闭"
        case .unsupported: return "当前设备不支持低功耗蓝牙"
        default: return "蓝牙初始化中…"
        }
    }
}
