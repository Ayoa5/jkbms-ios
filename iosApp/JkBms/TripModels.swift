import Foundation

/// 电池温度分桶（解决冬夏气温导致的续航大幅变化）
enum TempZone: String, Codable, CaseIterable, Identifiable {
    case cold = "cold"
    case mild = "mild"
    case warm = "warm"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cold: return "低温"
        case .mild: return "常温"
        case .warm: return "高温"
        }
    }

    var rangeHint: String {
        switch self {
        case .cold: return "<10°C"
        case .mild: return "10–25°C"
        case .warm: return ">25°C"
        }
    }

    var symbolName: String {
        switch self {
        case .cold: return "snowflake"
        case .mild: return "cloud.sun.fill"
        case .warm: return "sun.max.fill"
        }
    }

    static func from(tempC: Double?) -> TempZone {
        guard let t = tempC else { return .mild }
        if t < 10.0 { return .cold }
        if t <= 25.0 { return .mild }
        return .warm
    }
}

/// 行程来源：GPS 实时记录 / 手动补录里程校准
enum TripSource: String, Codable, Equatable {
    case gps
    case manual

    var label: String {
        switch self {
        case .gps: return "GPS 骑行"
        case .manual: return "手动校准"
        }
    }
}

/// 精简 GPS + 功率轨迹采样点（供地图路线与速度/功率曲线使用）
struct TrackPoint: Codable, Equatable, Identifiable {
    var id: TimeInterval { timestamp.timeIntervalSince1970 }
    let lat: Double
    let lon: Double
    let timestamp: Date
    let speedKmh: Double
    let powerW: Double
}

/// 单条行程记录（类似九号/小牛风格）
struct TripRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let source: TripSource
    let startTime: Date
    let endTime: Date
    let distanceKm: Double
    let durationSec: TimeInterval
    let avgSpeedKmh: Double
    let maxSpeedKmh: Double
    let startSoc: Double
    let endSoc: Double
    let startRemainAh: Double
    let endRemainAh: Double
    let consumedAh: Double
    let consumedWh: Double
    let peakPowerW: Double
    let avgBatteryTempC: Double?
    let tempZone: TempZone
    var includeInStats: Bool
    let track: [TrackPoint]
    var note: String?

    /// 每公里耗电（Ah/km），基于库仑计不受瞬时压降干扰
    var ahPerKm: Double {
        guard distanceKm > 0.05 else { return 0 }
        return consumedAh / distanceKm
    }

    /// 每公里能耗（Wh/km），直观对比不同路况与气温
    var whPerKm: Double {
        guard distanceKm > 0.05 else { return 0 }
        return consumedWh / distanceKm
    }

    var formattedDuration: String {
        let total = max(Int(durationSec), 0)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)小时\(m)分" }
        if m > 0 { return "\(m)分\(s)秒" }
        return "\(s)秒"
    }
}

/// 温区统计摘要
struct ZoneStat: Identifiable, Equatable {
    let zone: TempZone
    let sampleDistanceKm: Double
    let tripCount: Int
    let ahPerKm: Double?
    let whPerKm: Double?

    var id: String { zone.id }
}

/// 首页与行程页共用的长期动态续航估算结果
struct RangeEstimate: Equatable {
    let rangeKm: Double
    let isLearned: Bool
    let ahPerKm: Double?
    let whPerKm: Double?
    let estimatedFullRangeKm: Double
    let sampleDistanceKm: Double
    let sampleTripCount: Int
    let activeZone: TempZone
    let usedZoneSpecific: Bool

    var confidenceLabel: String {
        if !isLearned { return "预设估算" }
        if sampleDistanceKm >= 40 { return "高置信" }
        if sampleDistanceKm >= 15 { return "较准确" }
        return "初步校准"
    }

    var confidenceProgress: Double {
        min(max(sampleDistanceKm / 40.0, 0), 1.0)
    }

    var briefSubtitle: String {
        if isLearned, let wh = whPerKm {
            let prefix = usedZoneSpecific ? "\(activeZone.label)实测" : "综合实测"
            return String(format: "%@ %.1f Wh/km · 满电约 %.0f km", prefix, wh, estimatedFullRangeKm)
        }
        return String(format: "满电基准 %.0f km（骑满 3 km 自动学习）", estimatedFullRangeKm)
    }
}

/// 电量基准锚点（用于“手动补录校准”自动推算上次连接/充满至今的耗电 Ah）
struct EnergyAnchor: Codable, Equatable {
    let remainAh: Double
    let nominalAh: Double
    let soc: Double
    let totalVoltage: Double
    let batteryTempC: Double?
    let timestamp: Date
}

/// 正在进行中的实时骑行状态
struct ActiveTripState: Equatable {
    let startTime: Date
    var distanceKm: Double = 0
    var currentSpeedKmh: Double = 0
    var maxSpeedKmh: Double = 0
    var startSoc: Double
    var startRemainAh: Double
    var consumedAh: Double = 0
    var consumedWh: Double = 0
    var peakPowerW: Double = 0
    var trackCount: Int = 0

    var durationSec: TimeInterval {
        max(Date().timeIntervalSince(startTime), 1)
    }

    var avgSpeedKmh: Double {
        guard durationSec >= 5 else { return 0 }
        return distanceKm / (durationSec / 3600.0)
    }

    var liveWhPerKm: Double? {
        guard distanceKm >= 0.2, consumedWh > 0.5 else { return nil }
        return consumedWh / distanceKm
    }
}
