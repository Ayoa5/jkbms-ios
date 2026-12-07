import Foundation
import CoreLocation
import Combine

/// 行程记录与温区长期续航学习引擎：
/// - B 方案：支持前台及锁屏后台 GPS + BMS 实时融合记录（仅骑行时开启 GPS，结束即关零耗电）；
/// - C 方案：支持手动补录里程校准（自动结合锚点推算消耗 Ah 或按 SOC% 换算）；
/// - 续航算法：按电池温度分桶（低温/常温/高温）+ 近期加权移动平均（EWMA），自适应冬夏衰减。
@MainActor
final class TripManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var trips: [TripRecord] = []
    @Published private(set) var activeTrip: ActiveTripState?
    @Published private(set) var locationAuthStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var locationHint: String?
    @Published private(set) var lastAnchor: EnergyAnchor?

    /// 行程录制状态变更回调（供 BmsViewModel 控制退后台是否保持蓝牙连接）
    var onRecordingChange: ((Bool) -> Void)?

    var isRecording: Bool { activeTrip != nil }

    private let locationManager = CLLocationManager()
    private var lastLocation: CLLocation?
    private var lastTrackSavedLocation: CLLocation?
    private var lastTrackSavedAt: Date = .distantPast
    private var activeTrack: [TrackPoint] = []
    private var lastBmsData: BmsData?
    private var lastEnergyAt: Date?
    private var tempSum: Double = 0
    private var tempSamples: Int = 0
    private var continuousChargeStart: Date?

    private let fileURL: URL
    private let anchorKey = "tripEnergyAnchor_v1"

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("jk_trips_v1.json")
        super.init()

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.activityType = .automotiveNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
        locationAuthStatus = locationManager.authorizationStatus

        loadTrips()
        loadAnchor()
    }

    // MARK: - 实时 BMS 遥测注入

    func ingestBmsData(_ d: BmsData) {
        let now = Date()
        let prevData = lastBmsData
        lastBmsData = d

        // 维护手动补录的基准锚点（首次出现 / 充电后剩余容量上升超过 0.5Ah 时自动刷新锚点）
        updateAnchorIfNeeded(with: d)

        guard var active = activeTrip else { return }

        // 若插入充电器持续超过 15 秒，自动结束当前行程，避免充电污染耗电统计
        if d.charging {
            if let cs = continuousChargeStart {
                if now.timeIntervalSince(cs) >= 15 {
                    stopTrip(note: "检测到充电自动结束")
                    return
                }
            } else {
                continuousChargeStart = now
            }
        } else {
            continuousChargeStart = nil
        }

        // 累计电池温度均温（取 T1/T2 有效探头均值，均无效则暂不采样）
        if let batTemp = batteryTemperature(from: d) {
            tempSum += batTemp
            tempSamples += 1
        }

        // 累计库仑计消耗 Ah（优先以起始 remainAh 差值计，抗瞬时压降）
        let deltaAh = max(active.startRemainAh - d.remainAh, 0)
        active.consumedAh = max(active.consumedAh, deltaAh)

        // 累计物理能量消耗 Wh（放电积分，动能回收扣减，限制单步间隔防休眠跳变）
        if let prevTime = lastEnergyAt, !d.charging {
            let dt = now.timeIntervalSince(prevTime)
            if dt > 0 && dt < 10.0 {
                let dischargeW = -d.powerW // 放电为正，回收为负
                active.consumedWh = max(0, active.consumedWh + dischargeW * (dt / 3600.0))
            }
        } else if prevData == nil {
            active.consumedWh = active.consumedAh * d.totalVoltage
        }
        lastEnergyAt = now

        if d.discharging {
            active.peakPowerW = max(active.peakPowerW, d.absPowerW)
        }

        activeTrip = active
    }

    // MARK: - 开始 / 结束骑行记录（B 方案，支持锁屏后台）

    func startTrip(currentData: BmsData?) {
        guard activeTrip == nil else { return }
        locationHint = nil

        let status = locationManager.authorizationStatus
        locationAuthStatus = status
        switch status {
        case .notDetermined:
            // 先请求使用期间定位，随后系统可升级始终允许以支持锁屏记录
            locationManager.requestAlwaysAuthorization()
        case .denied, .restricted:
            locationHint = "定位权限未开启，请在系统设置中允许定位以记录里程"
        default:
            break
        }

        let startSoc = currentData?.soc ?? 0
        let startAh = currentData?.remainAh ?? 0
        activeTrip = ActiveTripState(
            startTime: Date(),
            startSoc: startSoc,
            startRemainAh: startAh
        )
        lastLocation = nil
        lastTrackSavedLocation = nil
        lastTrackSavedAt = .distantPast
        activeTrack.removeAll()
        lastEnergyAt = Date()
        tempSum = 0
        tempSamples = 0
        continuousChargeStart = nil

        if let d = currentData, let t = batteryTemperature(from: d) {
            tempSum = t
            tempSamples = 1
        }

        enableBackgroundLocationIfSupported(true)
        locationManager.startUpdatingLocation()
        onRecordingChange?(true)
    }

    @discardableResult
    func stopTrip(note: String? = nil) -> TripRecord? {
        guard let active = activeTrip else { return nil }

        locationManager.stopUpdatingLocation()
        enableBackgroundLocationIfSupported(false)
        activeTrip = nil
        lastLocation = nil
        lastEnergyAt = nil
        continuousChargeStart = nil
        onRecordingChange?(false)

        // 不足 0.15 km 视为误触/原地测试，不污染行程列表
        guard active.distanceKm >= 0.15 else {
            activeTrack.removeAll()
            return nil
        }

        let endData = lastBmsData
        let endSoc = endData?.soc ?? active.startSoc
        let endRemainAh = endData?.remainAh ?? max(active.startRemainAh - active.consumedAh, 0)
        let finalConsumedAh = max(active.consumedAh, max(active.startRemainAh - endRemainAh, 0))
        let avgVoltage = endData?.totalVoltage ?? 0
        let finalConsumedWh = active.consumedWh > 0.5 ? active.consumedWh : (finalConsumedAh * avgVoltage)
        let avgTemp: Double? = tempSamples > 0 ? (tempSum / Double(tempSamples)) : batteryTemperature(from: endData)
        let zone = TempZone.from(tempC: avgTemp)

        // 达到有效门槛（>= 0.5 km 且耗电 >= 0.05 Ah）默认纳入长期续航统计
        let validForModel = active.distanceKm >= 0.5 && finalConsumedAh >= 0.05

        let record = TripRecord(
            id: UUID(),
            source: .gps,
            startTime: active.startTime,
            endTime: Date(),
            distanceKm: active.distanceKm,
            durationSec: active.durationSec,
            avgSpeedKmh: active.avgSpeedKmh,
            maxSpeedKmh: active.maxSpeedKmh,
            startSoc: active.startSoc,
            endSoc: endSoc,
            startRemainAh: active.startRemainAh,
            endRemainAh: endRemainAh,
            consumedAh: finalConsumedAh,
            consumedWh: finalConsumedWh,
            peakPowerW: active.peakPowerW,
            avgBatteryTempC: avgTemp,
            tempZone: zone,
            includeInStats: validForModel,
            track: activeTrack,
            note: note
        )
        activeTrack.removeAll()

        trips.insert(record, at: 0)
        // 最多保留最近 200 条行程
        if trips.count > 200 {
            trips.removeLast(trips.count - 200)
        }
        persistTrips()

        // 结束后顺手把锚点推进到当前电量，便于下次手动补录
        if let d = endData {
            saveAnchor(from: d)
        }
        return record
    }

    // MARK: - C 方案：手动补录里程校准

    func addManualCalibration(
        distanceKm: Double,
        consumedAh: Double,
        startSoc: Double,
        endSoc: Double,
        voltage: Double,
        batteryTempC: Double?,
        note: String?
    ) {
        guard distanceKm >= 0.3, consumedAh > 0.02 else { return }
        let now = Date()
        let v = voltage > 10 ? voltage : (lastBmsData?.totalVoltage ?? lastAnchor?.totalVoltage ?? 72.0)
        let consumedWh = consumedAh * v
        let zone = TempZone.from(tempC: batteryTempC)
        let endAh = lastBmsData?.remainAh ?? 0

        let record = TripRecord(
            id: UUID(),
            source: .manual,
            startTime: now,
            endTime: now,
            distanceKm: distanceKm,
            durationSec: 0,
            avgSpeedKmh: 0,
            maxSpeedKmh: 0,
            startSoc: startSoc,
            endSoc: endSoc,
            startRemainAh: endAh + consumedAh,
            endRemainAh: endAh,
            consumedAh: consumedAh,
            consumedWh: consumedWh,
            peakPowerW: 0,
            avgBatteryTempC: batteryTempC,
            tempZone: zone,
            includeInStats: true,
            track: [],
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? note : nil
        )
        trips.insert(record, at: 0)
        persistTrips()

        if let d = lastBmsData {
            saveAnchor(from: d)
        }
    }

    /// 重置手动校准基准锚点到当前实时电量
    func resetAnchorToCurrent() {
        if let d = lastBmsData {
            saveAnchor(from: d)
        }
    }

    // MARK: - 行程管理

    func toggleIncludeInStats(id: UUID) {
        guard let idx = trips.firstIndex(where: { $0.id == id }) else { return }
        trips[idx].includeInStats.toggle()
        persistTrips()
    }

    func deleteTrip(id: UUID) {
        trips.removeAll { $0.id == id }
        persistTrips()
    }

    // MARK: - 温区 + 近期加权长期续航估算核心算法

    func estimateRange(for data: BmsData, fallbackFullRangeKm: Double) -> RangeEstimate {
        let currentTemp = batteryTemperature(from: data)
        let activeZone = TempZone.from(tempC: currentTemp)
        let validTrips = trips
            .filter { $0.includeInStats && $0.distanceKm >= 0.3 && $0.consumedAh > 0.02 }
            .sorted { $0.endTime < $1.endTime } // 按时间从早到晚排列供 EWMA 迭代

        // 1) 优先取当前电池温区内的样本
        let zoneTrips = validTrips.filter { $0.tempZone == activeZone }.suffix(25)
        let zoneDist = zoneTrips.reduce(0.0) { $0 + $1.distanceKm }

        if zoneDist >= 3.0, let (ahPerKm, whPerKm) = weightedConsumption(Array(zoneTrips)) {
            let estRange = max(0, min(data.remainAh / ahPerKm, 999))
            let fullEst = data.nominalAh > 0 ? min(data.nominalAh / ahPerKm, 999) : fallbackFullRangeKm
            return RangeEstimate(
                rangeKm: estRange,
                isLearned: true,
                ahPerKm: ahPerKm,
                whPerKm: whPerKm,
                estimatedFullRangeKm: fullEst,
                sampleDistanceKm: zoneDist,
                sampleTripCount: zoneTrips.count,
                activeZone: activeZone,
                usedZoneSpecific: true
            )
        }

        // 2) 当前温区样本不足 3km 时，回退到全量近期样本
        let recentAll = Array(validTrips.suffix(30))
        let totalDist = recentAll.reduce(0.0) { $0 + $1.distanceKm }

        if totalDist >= 3.0, let (ahPerKm, whPerKm) = weightedConsumption(recentAll) {
            let estRange = max(0, min(data.remainAh / ahPerKm, 999))
            let fullEst = data.nominalAh > 0 ? min(data.nominalAh / ahPerKm, 999) : fallbackFullRangeKm
            return RangeEstimate(
                rangeKm: estRange,
                isLearned: true,
                ahPerKm: ahPerKm,
                whPerKm: whPerKm,
                estimatedFullRangeKm: fullEst,
                sampleDistanceKm: totalDist,
                sampleTripCount: recentAll.count,
                activeZone: activeZone,
                usedZoneSpecific: false
            )
        }

        // 3) 样本不足 3 km：无缝沿用满电预设里程
        let fallbackRange = remainingRangeKm(soc: data.soc, fullRangeKm: fallbackFullRangeKm)
        return RangeEstimate(
            rangeKm: fallbackRange,
            isLearned: false,
            ahPerKm: nil,
            whPerKm: nil,
            estimatedFullRangeKm: fallbackFullRangeKm,
            sampleDistanceKm: totalDist,
            sampleTripCount: recentAll.count,
            activeZone: activeZone,
            usedZoneSpecific: false
        )
    }

    /// 三个温区各自的能耗统计（供行程页顶部对比展示）
    func zoneStats() -> [ZoneStat] {
        let validTrips = trips
            .filter { $0.includeInStats && $0.distanceKm >= 0.3 && $0.consumedAh > 0.02 }
            .sorted { $0.endTime < $1.endTime }

        return TempZone.allCases.map { zone in
            let subset = Array(validTrips.filter { $0.tempZone == zone }.suffix(25))
            let dist = subset.reduce(0.0) { $0 + $1.distanceKm }
            let pair = dist >= 0.5 ? weightedConsumption(subset) : nil
            return ZoneStat(
                zone: zone,
                sampleDistanceKm: dist,
                tripCount: subset.count,
                ahPerKm: pair?.0,
                whPerKm: pair?.1
            )
        }
    }

    /// 距离加权指数移动平均（EWMA）：
    /// - 越近的行程权重越高；单趟距离越长贡献越大（单趟最大权重上限 0.35 防单次离群拉偏）
    private func weightedConsumption(_ orderedTrips: [TripRecord]) -> (Double, Double)? {
        guard !orderedTrips.isEmpty else { return nil }
        var ewmaAh = orderedTrips[0].ahPerKm
        var ewmaWh = orderedTrips[0].whPerKm

        for t in orderedTrips.dropFirst() {
            // 合理物理范围守门，过滤极端异常值
            guard t.ahPerKm > 0.01 && t.ahPerKm < 20.0 else { continue }
            let alpha = min(max(0.12 + t.distanceKm * 0.018, 0.14), 0.35)
            ewmaAh = (1.0 - alpha) * ewmaAh + alpha * t.ahPerKm
            if t.whPerKm > 1.0 && t.whPerKm < 500.0 {
                ewmaWh = (1.0 - alpha) * ewmaWh + alpha * t.whPerKm
            }
        }
        guard ewmaAh > 0.005 else { return nil }
        return (ewmaAh, ewmaWh)
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.locationAuthStatus = status
            if status == .denied || status == .restricted {
                self.locationHint = "定位权限被拒绝，请在系统设置中开启以统计里程"
            } else {
                self.locationHint = nil
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !locations.isEmpty else { return }
        Task { @MainActor [weak self] in
            self?.processLocations(locations)
        }
    }

    private func processLocations(_ locations: [CLLocation]) {
        guard var active = activeTrip else { return }

        for loc in locations {
            // 过滤精度差（> 28m）与过期缓存点（> 5s）
            guard loc.horizontalAccuracy > 0,
                  loc.horizontalAccuracy <= 28.0,
                  abs(loc.timestamp.timeIntervalSinceNow) <= 5.0 else { continue }

            let rawSpeedKmh = loc.speed >= 0 ? loc.speed * 3.6 : 0

            if let prev = lastLocation {
                let dt = loc.timestamp.timeIntervalSince(prev.timestamp)
                guard dt > 0.2 else { continue }
                let deltaMeters = loc.distance(from: prev)
                let derivedSpeedKmh = (deltaMeters / dt) * 3.6

                // 过滤隧道出洞瞬移（> 135 km/h）与原地 GPS 抖动（< 4m 且速度 < 1.5 km/h）
                guard derivedSpeedKmh <= 135.0 else {
                    lastLocation = loc
                    continue
                }

                let effectiveSpeed = rawSpeedKmh > 0.5 ? rawSpeedKmh : derivedSpeedKmh
                if deltaMeters >= 4.0 && effectiveSpeed >= 1.5 {
                    active.distanceKm += deltaMeters / 1000.0
                    active.currentSpeedKmh = effectiveSpeed
                    active.maxSpeedKmh = max(active.maxSpeedKmh, effectiveSpeed)
                    lastLocation = loc
                } else {
                    active.currentSpeedKmh = effectiveSpeed < 1.5 ? 0 : effectiveSpeed
                }
            } else {
                lastLocation = loc
                active.currentSpeedKmh = rawSpeedKmh >= 1.5 ? rawSpeedKmh : 0
            }

            // 降频保存轨迹点：移动 >= 15m 或距离上次记录 >= 3s
            let movedEnough = lastTrackSavedLocation.map { loc.distance(from: $0) >= 15.0 } ?? true
            let timeEnough = loc.timestamp.timeIntervalSince(lastTrackSavedAt) >= 3.0
            if movedEnough && timeEnough {
                let power = lastBmsData?.absPowerW ?? 0
                activeTrack.append(TrackPoint(
                    lat: loc.coordinate.latitude,
                    lon: loc.coordinate.longitude,
                    timestamp: loc.timestamp,
                    speedKmh: active.currentSpeedKmh,
                    powerW: power
                ))
                lastTrackSavedLocation = loc
                lastTrackSavedAt = loc.timestamp
                active.trackCount = activeTrack.count
            }
        }

        activeTrip = active
    }

    // MARK: - 辅助方法与持久化

    func batteryTemperature(from d: BmsData?) -> Double? {
        guard let d = d else { return nil }
        switch (d.temp1, d.temp2) {
        case (let a?, let b?): return (a + b) / 2.0
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return nil
        }
    }

    private func enableBackgroundLocationIfSupported(_ enabled: Bool) {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        guard modes.contains("location") else { return }
        locationManager.allowsBackgroundLocationUpdates = enabled
        locationManager.showsBackgroundLocationIndicator = enabled
    }

    private func updateAnchorIfNeeded(with d: BmsData) {
        guard d.remainAh > 0 else { return }
        if let anchor = lastAnchor {
            // 检测到用户刚充完电（剩余容量明显增加 > 0.5 Ah），自动刷新基准锚点
            if d.remainAh > anchor.remainAh + 0.5 {
                saveAnchor(from: d)
            }
        } else {
            saveAnchor(from: d)
        }
    }

    private func saveAnchor(from d: BmsData) {
        let anchor = EnergyAnchor(
            remainAh: d.remainAh,
            nominalAh: d.nominalAh,
            soc: d.soc,
            totalVoltage: d.totalVoltage,
            batteryTempC: batteryTemperature(from: d),
            timestamp: Date()
        )
        lastAnchor = anchor
        if let encoded = try? JSONEncoder().encode(anchor) {
            UserDefaults.standard.set(encoded, forKey: anchorKey)
        }
    }

    private func loadAnchor() {
        guard let raw = UserDefaults.standard.data(forKey: anchorKey),
              let decoded = try? JSONDecoder().decode(EnergyAnchor.self, from: raw) else { return }
        lastAnchor = decoded
    }

    private func loadTrips() {
        guard let raw = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([TripRecord].self, from: raw) else { return }
        trips = decoded
    }

    private func persistTrips() {
        guard let encoded = try? JSONEncoder().encode(trips) else { return }
        try? encoded.write(to: fileURL, options: .atomic)
    }
}
