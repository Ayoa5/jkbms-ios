import Foundation

/// 主动均衡动作状态
enum BalanceAction: Int, Codable, Equatable {
    case off = 0
    case charging = 1
    case discharging = 2

    var label: String {
        switch self {
        case .off: return "关闭"
        case .charging: return "充电均衡"
        case .discharging: return "放电均衡"
        }
    }

    var isActive: Bool { self != .off }
}

/// 一次 BMS 遥测读数（支持 Codable 本地快照缓存）
/// 单位约定：电压 V / 电流 A（正=充电，负=放电）/ 温度 °C / 容量 Ah / 线阻 Ω
struct BmsData: Codable, Equatable {
    var soc: Double = 0
    var remainAh: Double = 0
    var nominalAh: Double = 0
    var totalVoltage: Double = 0
    var current: Double = 0
    var mosTemp: Double? = nil
    var temp1: Double? = nil
    var temp2: Double? = nil
    var cellVoltages: [Double] = []
    var cellResistances: [Double] = []
    var wireResistanceWarningMask: UInt32 = 0
    var balanceCurrent: Double = 0
    var balanceAction: BalanceAction = .off
    var chargingMosOn: Bool = false
    var dischargingMosOn: Bool = false
    var prechargeOn: Bool = false
    var alarmBitmask: UInt32 = 0
    var alarms: [String] = []
    var cycleCount: Int = 0
    var cycleCapacityAh: Double = 0
    var soh: Double = 0
    var uptimeSeconds: UInt32 = 0
    var timestamp: Date = Date()

    /// 充放电状态判定（0.25A 死区防抖）
    var charging: Bool { current > 0.25 }
    var discharging: Bool { current < -0.25 }
    var statusText: String {
        if charging { return "充电中" }
        if discharging { return "放电中" }
        return "待机"
    }

    /// 实时功率（W，带符号）与绝对功率
    var powerW: Double { totalVoltage * current }
    var absPowerW: Double { abs(powerW) }

    /// 估算剩余能量（Wh）
    var remainWh: Double { remainAh * totalVoltage }

    var cellCount: Int { cellVoltages.count }
    var avgCell: Double {
        guard !cellVoltages.isEmpty else { return 0 }
        return cellVoltages.reduce(0, +) / Double(cellVoltages.count)
    }
    var maxCell: Double { cellVoltages.max() ?? 0 }
    var minCell: Double { cellVoltages.min() ?? 0 }
    var deltaMv: Int { Int(((maxCell - minCell) * 1000).rounded()) }
    var maxCellIndex: Int { (cellVoltages.firstIndex(of: maxCell) ?? 0) + 1 }
    var minCellIndex: Int { (cellVoltages.firstIndex(of: minCell) ?? 0) + 1 }

    var hasAlarms: Bool { !alarms.isEmpty || alarmBitmask != 0 }

    /// 充电/放电预估剩余时间文案
    var estimatedTimeText: String? {
        if charging && current >= 0.5 {
            let needAh = max(nominalAh - remainAh, 0)
            guard needAh > 0.05 else { return "即将充满" }
            let hours = needAh / current
            guard hours < 200 else { return nil }
            return "约 \(Self.formatHours(hours)) 充满"
        } else if discharging && abs(current) >= 0.5 {
            guard remainAh > 0.05 else { return "电量见底" }
            let hours = remainAh / abs(current)
            guard hours < 200 else { return nil }
            return "约可用 \(Self.formatHours(hours))"
        }
        return nil
    }

    /// 格式化总运行时长
    var formattedUptime: String {
        let total = Int(uptimeSeconds)
        guard total > 0 else { return "--" }
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        if days > 0 { return "\(days)天\(hours)时" }
        if hours > 0 { return "\(hours)时\(mins)分" }
        return "\(mins)分"
    }

    /// 指定串是否存在线阻告警（0-based）
    func hasWireWarning(at index: Int) -> Bool {
        guard index >= 0 && index < 32 else { return false }
        return ((wireResistanceWarningMask >> UInt32(index)) & 1) == 1
    }

    private static func formatHours(_ hours: Double) -> String {
        let totalMinutes = max(Int((hours * 60).rounded()), 1)
        let h = totalMinutes / 60
        let m = totalMinutes % 60
        if h > 0 && m > 0 { return "\(h)小时\(m)分" }
        if h > 0 { return "\(h)小时" }
        return "\(m)分钟"
    }
}

/// 0x03 设备信息帧解析结果
struct DeviceInfo: Codable, Equatable {
    var vendorId: String = ""
    var hardwareVersion: String = ""
    var softwareVersion: String = ""
    var deviceName: String = ""
    var passcode: String = ""

    /// 硬件主版本号（如 "11.XA" -> 11），用于自动区分 JK02_24S / JK02_32S
    var hardwareMajorVersion: Int? {
        let digits = hardwareVersion.prefix { $0.isNumber }
        return Int(digits)
    }

    /// 是否为旧版 24S 协议布局（硬件版本 < 11）
    var isLegacy24S: Bool {
        guard let major = hardwareMajorVersion else { return false }
        return major > 0 && major < 11
    }
}

/// 已记住的保护板设备（支持多设备与自定义别名）
struct SavedDevice: Codable, Identifiable, Equatable {
    let id: String
    var bleName: String
    var alias: String?
    var lastConnectedAt: Date

    var displayName: String {
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? bleName : trimmed
    }
}

/// 实时功率/电流采样点（供趋势迷你图展示）
struct PowerSample: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    let powerW: Double
    let currentA: Double
}

/// 剩余续航 = 满电预设里程 × SOC%
func remainingRangeKm(soc: Double, fullRangeKm: Double) -> Double {
    min(max(soc, 0), 100) / 100 * fullRangeKm
}
