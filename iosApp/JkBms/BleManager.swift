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
    static let writeFallbackCharUUID = CBUUID(string: "FFE2")

    var onStateChange: ((ConnectionState) -> Void)?
    var onData: ((BmsData) -> Void)?
    var onDeviceInfo: ((DeviceInfo) -> Void)?
    var onDevices: (([Device]) -> Void)?
    var onConnectedDevice: ((String, String) -> Void)?
    /// 底层握手与收包诊断摘要（便于快速定位连接卡点）
    var onDiagnostic: ((String) -> Void)?
    /// 连接各阶段毫秒级耗时统计（建链 / 服务 / 首帧）
    var onTiming: ((String) -> Void)?

    /// 是否在读取实时数据前强制通过 0x97 校验密码（默认关闭）
    var requirePasswordCheck: Bool = false
    var password: String = "1234"
    /// 是否扫描所有蓝牙设备（关闭时仅扫描广播 0xFFE0 的极空保护板，速度最快）
    var scanAllDevices: Bool = false
    /// 行程记录进行中置为 true，退后台时不自动断连，保证锁屏揣兜持续记电
    var keepAliveInBackground: Bool = false

    private(set) var state: ConnectionState = .disconnected {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var buffer: [UInt8] = []
    private var frameCounter: UInt8 = 0
    private var authenticated = true
    private var receivedFirstDataFrame = false
    private var deviceInfoReceived = false
    private var sentInitial96 = false
    private var legacy24S = false
    private var latestDeviceInfo: DeviceInfo?
    private var totalRxBytes = 0
    private var crcFailCount = 0
    private var triedFallbackDiscoverAllChars = false

    private var tConnectStart = Date()
    private var tConnected = Date()
    private var tNotifyReady = Date()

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
        writeChar = nil
        notifyChar = nil
        buffer.removeAll()
        receivedFirstDataFrame = false
        deviceInfoReceived = false
        totalRxBytes = 0
        crcFailCount = 0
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
        // 若正在记录骑行行程，保持蓝牙连接以便锁屏持续采电；否则 60 秒后优雅释放通道
        guard !keepAliveInBackground else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.keepAliveInBackground else { return }
            if self.peripheral != nil {
                self.disconnect(userInitiated: false)
            }
        }
        backgroundDisconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0, execute: work)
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
        writeChar = nil
        notifyChar = nil
        receivedFirstDataFrame = false
        deviceInfoReceived = false
        sentInitial96 = false
        triedFallbackDiscoverAllChars = false
        totalRxBytes = 0
        crcFailCount = 0
        latestDeviceInfo = nil
        authenticated = !requirePasswordCheck
        peripheral = p
        p.delegate = self

        tConnectStart = Date()
        onDiagnostic?("发起 BLE 连接…")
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
        tConnected = Date()
        if let name = p.name, !name.isEmpty {
            targetDeviceName = name
        }
        state = .connected(targetDeviceName)
        onConnectedDevice?(p.identifier.uuidString, targetDeviceName)
        onDiagnostic?("已建链，发现 0xFFE0 服务…")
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
        writeChar = nil
        notifyChar = nil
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
        onDiagnostic?("发现 0xFFE1 特征…")
        // 先定向单查 0xFFE1 减少 GATT 往返，未找到时再自动兜底枚举
        p.discoverCharacteristics([Self.charUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard error == nil else {
            state = .failed("发现特征失败：\(error?.localizedDescription ?? "未知")")
            return
        }
        let chs = s.characteristics ?? []
        if chs.isEmpty && !triedFallbackDiscoverAllChars {
            triedFallbackDiscoverAllChars = true
            p.discoverCharacteristics(nil, for: s)
            return
        }
        guard !chs.isEmpty else {
            state = .failed("未找到数据特征 (0xFFE1)")
            return
        }
        let ffe1 = chs.first(where: { $0.uuid == Self.charUUID })
        notifyChar = ffe1 ?? chs.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        writeChar = (ffe1 != nil && (ffe1!.properties.contains(.writeWithoutResponse) || ffe1!.properties.contains(.write)))
            ? ffe1
            : chs.first(where: { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) }) ?? notifyChar

        guard let n = notifyChar, writeChar != nil else {
            state = .failed("特征不支持通知读写")
            return
        }
        onDiagnostic?("开启通知 (0x\(n.uuid.uuidString))…")
        p.setNotifyValue(true, for: n)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == notifyChar?.uuid else { return }
        if let e = error {
            state = .failed("开启通知失败：\(e.localizedDescription)")
            scheduleReconnect(delay: 1.5)
            return
        }
        guard ch.isNotifying else { return }
        tNotifyReady = Date()

        // 极空保护板固件要求先发 0x97 再发 0x96 才会激活 0x02 实时流。
        // 压缩流水线间隔至 45ms，且避免收到 0x03 后二次重发 0x96 导致多吐一整帧 0x01（提速 ~400-600ms）。
        if requirePasswordCheck {
            authenticated = false
            onDiagnostic?("已发 0x97 校验密码…")
            sendCommand(0x97, preferWithResponse: false)
        } else {
            authenticated = true
            sentInitial96 = false
            onDiagnostic?("极速握手 0x97 → 0x96…")
            sendCommand(0x97, preferWithResponse: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
                guard let self = self, self.peripheral?.state == .connected, !self.receivedFirstDataFrame, !self.sentInitial96 else { return }
                self.sentInitial96 = true
                self.sendCommand(0x96, preferWithResponse: false)
            }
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
        totalRxBytes += chunk.count
        if !receivedFirstDataFrame {
            onDiagnostic?("正在收包：累计 \(totalRxBytes) B")
        }
        buffer.append(contentsOf: chunk)

        // 在缓冲区内循环查找并切出完整 300 字节帧（兼容粘包与丢包恢复）
        while let headerIdx = findHeaderIndex(in: buffer) {
            if headerIdx > 0 {
                buffer.removeFirst(headerIdx)
            }
            guard buffer.count >= JkProtocol.frameSize else { break }

            let candidate = Array(buffer[0..<JkProtocol.frameSize])
            let frameType = candidate[4]
            if JkProtocol.verifyChecksum(candidate) {
                crcFailCount = 0
                buffer.removeFirst(JkProtocol.frameSize)
                handleValidFrame(candidate, strictCrcPassed: true)
            } else if frameType == 0x01 || frameType == 0x02 || frameType == 0x03 {
                // 兼容极少数末尾校验字节非标准累加和的固件：连续出现有效类型帧时做物理合理性兜底放行
                crcFailCount += 1
                if crcFailCount >= 2 {
                    buffer.removeFirst(JkProtocol.frameSize)
                    handleValidFrame(candidate, strictCrcPassed: false)
                } else {
                    buffer.removeFirst(4)
                }
            } else {
                // 伪帧头：跳过 4 字节继续向后找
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

    private func handleValidFrame(_ frame: [UInt8], strictCrcPassed: Bool) {
        switch frame[4] {
        case 0x03: // 设备信息帧
            guard let info = JkProtocol.parseDeviceInfo(frame) else { return }
            deviceInfoReceived = true
            latestDeviceInfo = info
            legacy24S = info.isLegacy24S
            onDeviceInfo?(info)
            if requirePasswordCheck && !authenticated {
                evaluatePassword(info)
            } else if !receivedFirstDataFrame && !sentInitial96 {
                sentInitial96 = true
                onDiagnostic?("收到设备信息(\(info.hardwareVersion))，拉取首帧…")
                sendCommand(0x96, preferWithResponse: false)
            }

        case 0x01: // 设置帧（0x96 触发后保护板会先回 0x01 再持续推 0x02）
            if !receivedFirstDataFrame {
                onDiagnostic?("收到配置帧(0x01)，等待实时电芯帧…")
            }

        case 0x02: // 实时电芯与状态帧
            guard authenticated else { return }
            if let data = JkProtocol.parseCellInfo(frame, legacy24S: legacy24S) {
                // 非严格 CRC 放行时增加物理合理性守门，防止乱码闪屏
                if !strictCrcPassed {
                    guard data.totalVoltage > 3.0 && data.totalVoltage < 250.0,
                          data.soc >= 0 && data.soc <= 100,
                          data.minCell > 0.5 && data.maxCell < 5.5 else { return }
                }
                if !receivedFirstDataFrame {
                    receivedFirstDataFrame = true
                    stopHandshakeRetry()
                    startWatchdog()
                    let now = Date()
                    let msConn = max(Int(tConnected.timeIntervalSince(tConnectStart) * 1000), 0)
                    let msGatt = max(Int(tNotifyReady.timeIntervalSince(tConnected) * 1000), 0)
                    let msFrame = max(Int(now.timeIntervalSince(tNotifyReady) * 1000), 0)
                    let msTotal = max(Int(now.timeIntervalSince(tConnectStart) * 1000), 0)
                    onTiming?("建链 \(msConn)ms · 特征 \(msGatt)ms · 首帧 \(msFrame)ms（共 \(msTotal)ms）")
                    onDiagnostic?("")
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

    // MARK: - 主动请求设备信息

    func requestDeviceInfo() {
        guard !deviceInfoReceived, peripheral?.state == .connected else { return }
        sendCommand(0x97, preferWithResponse: false)
    }

    // MARK: - 写指令与快速重试 / 看门狗

    private func sendCommand(_ cmd: UInt8, preferWithResponse: Bool) {
        guard let p = peripheral, p.state == .connected, let ch = writeChar else { return }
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

    /// 握手阶段 900ms 快速重发，兼顾 0x97 激活与 0x96 拉流
    private func startHandshakeRetry() {
        stopHandshakeRetry()
        handshakeRetries = 0
        handshakeRetryTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.receivedFirstDataFrame {
                self.stopHandshakeRetry()
                return
            }
            self.handshakeRetries += 1
            if self.handshakeRetries <= 4 {
                let useResp = self.handshakeRetries >= 2
                if !self.deviceInfoReceived {
                    self.sendCommand(0x97, preferWithResponse: useResp)
                }
                if self.authenticated {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self = self, !self.receivedFirstDataFrame else { return }
                        self.sendCommand(0x96, preferWithResponse: useResp)
                    }
                }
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
