import SwiftUI
import Charts

// MARK: - 顶部连接状态横幅（离线缓存 / 重连中 / 失败提示）
struct ConnectionBanner: View {
    @ObservedObject var vm: BmsViewModel
    let onManageDevices: () -> Void

    var body: some View {
        if !vm.isLiveData {
            HStack(spacing: 10) {
                if vm.connectionState.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: bannerIcon)
                        .foregroundStyle(bannerColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.statusDetailText)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let d = vm.data {
                        HStack(spacing: 4) {
                            Text("当前展示缓存快照 ·")
                            Text(d.timestamp, style: .relative)
                            Text("前")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if vm.isAuthFailed {
                    Button("重验") { vm.retryPasswordAuth() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                } else if !vm.connectionState.isBusy {
                    Button(vm.ble.lastDeviceId != nil ? "重连" : "扫描") {
                        if vm.ble.lastDeviceId != nil {
                            vm.reconnectLast()
                        } else {
                            onManageDevices()
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(bannerColor.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(bannerColor.opacity(0.28), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private var bannerIcon: String {
        switch vm.connectionState {
        case .authFailed, .failed, .bluetoothUnavailable: return "exclamationmark.triangle.fill"
        default: return "clock.arrow.circlepath"
        }
    }

    private var bannerColor: Color {
        switch vm.connectionState {
        case .authFailed, .failed, .bluetoothUnavailable: return .red
        case .reconnecting, .connecting, .scanning: return .orange
        default: return .secondary
        }
    }
}

// MARK: - 真实保护告警横幅（仅在告警位掩码非零时出现）
struct AlarmBanner: View {
    let alarms: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                Text("保护板触发告警 (\(alarms.count)项)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                Spacer()
            }
            FlowTagList(tags: alarms, tint: .red)
        }
        .padding(14)
        .background(Color.red.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

/// 简单的多标签换行展示
private struct FlowTagList: View {
    let tags: [String]
    let tint: Color

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}

// MARK: - 顶部核心电量与状态主卡
struct HeroCard: View {
    let data: BmsData
    let estimate: RangeEstimate
    let isLive: Bool
    let onEditRange: () -> Void

    private var socFraction: Double {
        min(max(data.soc, 0), 100) / 100.0
    }

    private var socTint: Color {
        if !isLive { return .secondary }
        if data.charging { return .blue }
        if data.soc <= 15 { return .red }
        if data.soc <= 30 { return .orange }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 第一行：电量与预估续航
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text("剩余电量")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        StatusBadge(data: data, isLive: isLive)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(format: "%.0f", data.soc))
                            .font(.system(size: 42, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(socTint)
                        Text("%")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button(action: onEditRange) {
                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(estimate.isLearned ? estimate.confidenceLabel : "预估续航")
                                .font(.caption)
                                .foregroundStyle(estimate.isLearned ? .green : .secondary)
                            Image(systemName: estimate.isLearned ? "sparkles" : "slider.horizontal.3")
                                .font(.caption2)
                                .foregroundStyle(estimate.isLearned ? .green : .blue)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(String(format: "%.1f", estimate.rangeKm))
                                .font(.system(size: 36, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .foregroundStyle(isLive ? .primary : .secondary)
                            Text("km")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        Text(estimate.briefSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .buttonStyle(.plain)
            }

            // 原生渐变胶囊进度条（替代变形拉伸的 ProgressView）
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [socTint.opacity(0.75), socTint],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(geo.size.width * socFraction, socFraction > 0 ? 10 : 0))
                        .animation(.easeInOut(duration: 0.35), value: socFraction)
                }
            }
            .frame(height: 10)

            // 容量 / 剩余能量 / 充放电预计时间
            HStack {
                Text(String(format: "%.1f / %.1f Ah · %.0f Wh", data.remainAh, data.nominalAh, data.remainWh))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if let eta = data.estimatedTimeText {
                    Text(eta)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(data.charging ? .blue : .orange)
                }
            }

            Divider()

            // 三大核心状态胶囊：充电 MOS / 放电 MOS / 主动均衡
            HStack(spacing: 8) {
                MosPill(
                    title: "充电",
                    isOn: data.chargingMosOn,
                    icon: "bolt.fill",
                    activeColor: .blue
                )
                MosPill(
                    title: "放电",
                    isOn: data.dischargingMosOn,
                    icon: "arrow.up.right.circle.fill",
                    activeColor: .green
                )
                BalancePill(
                    action: data.balanceAction,
                    currentA: data.balanceCurrent
                )
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}

private struct StatusBadge: View {
    let data: BmsData
    let isLive: Bool

    var body: some View {
        let color: Color = !isLive ? .secondary : (data.charging ? .blue : (data.discharging ? .orange : .secondary))
        let icon: String = data.charging ? "bolt.fill" : (data.discharging ? "flame.fill" : "moon.zzz.fill")
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(data.statusText)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }
}

private struct MosPill: View {
    let title: String
    let isOn: Bool
    let icon: String
    let activeColor: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
            Text(title)
                .font(.caption2.weight(.medium))
            Spacer(minLength: 2)
            Text(isOn ? "开" : "关")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(isOn ? activeColor : .secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(isOn ? activeColor.opacity(0.13) : Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct BalancePill: View {
    let action: BalanceAction
    let currentA: Double

    var body: some View {
        let active = action.isActive && abs(currentA) >= 0.01
        let tint: Color = active ? .purple : .secondary
        HStack(spacing: 4) {
            Image(systemName: active ? "arrow.left.arrow.right.circle.fill" : "equal.circle")
                .font(.caption2)
            Text(active ? String(format: "%.2fA", abs(currentA)) : "均衡")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
            if !active {
                Spacer(minLength: 2)
                Text("关")
                    .font(.caption2.weight(.semibold))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(active ? tint.opacity(0.14) : Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 规整等高 3×2 核心指标网格
struct CoreMetricsGrid: View {
    let data: BmsData
    let onShowCells: () -> Void

    private var powerFormatted: (value: String, unit: String) {
        let w = data.absPowerW
        if w >= 1000 {
            return (String(format: "%.2f", w / 1000.0), "kW")
        }
        return (String(format: "%.0f", w), "W")
    }

    private var deltaColor: Color {
        if data.deltaMv >= 40 { return .red }
        if data.deltaMv >= 15 { return .orange }
        return .green
    }

    private var mosTempColor: Color {
        guard let t = data.mosTemp else { return .secondary }
        if t >= 70 { return .red }
        if t >= 55 { return .orange }
        return .primary
    }

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)
        LazyVGrid(columns: columns, spacing: 10) {
            MetricCard(
                label: "总电压",
                value: String(format: "%.2f", data.totalVoltage),
                unit: "V",
                subtitle: "\(data.cellCount)串电池"
            )
            MetricCard(
                label: data.charging ? "充电电流" : (data.discharging ? "放电电流" : "实时电流"),
                value: String(format: "%.1f", abs(data.current)),
                unit: "A",
                valueColor: data.charging ? .blue : (data.discharging ? .orange : .primary),
                subtitle: data.charging ? "流入电池" : (data.discharging ? "负载输出" : "静置")
            )
            MetricCard(
                label: data.charging ? "充电功率" : (data.discharging ? "输出功率" : "实时功率"),
                value: powerFormatted.value,
                unit: powerFormatted.unit,
                valueColor: data.charging ? .blue : (data.discharging ? .orange : .primary),
                subtitle: data.statusText
            )

            Button(action: onShowCells) {
                MetricCard(
                    label: "平均电芯",
                    value: String(format: "%.3f", data.avgCell),
                    unit: "V",
                    subtitle: "查看各串 ›",
                    subtitleColor: .blue
                )
            }
            .buttonStyle(.plain)

            Button(action: onShowCells) {
                MetricCard(
                    label: "最大压差",
                    value: "\(data.deltaMv)",
                    unit: "mV",
                    valueColor: deltaColor,
                    subtitle: "C\(data.maxCellIndex) - C\(data.minCellIndex)"
                )
            }
            .buttonStyle(.plain)

            MetricCard(
                label: "MOS 温度",
                value: formatTemp(data.mosTemp),
                unit: data.mosTemp == nil ? "" : "°C",
                valueColor: mosTempColor,
                subtitle: "功率管"
            )
        }
    }
}

private struct MetricCard: View {
    let label: String
    let value: String
    let unit: String
    var valueColor: Color = .primary
    var subtitle: String = ""
    var subtitleColor: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(valueColor)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(subtitleColor)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - 温度与保护状态行
struct TempAndProtectionRow: View {
    let data: BmsData
    let onTapProtection: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            SmallStatCard(label: "T1 探头", value: formatTempWithUnit(data.temp1))
            SmallStatCard(label: "T2 探头", value: formatTempWithUnit(data.temp2))
            Button(action: onTapProtection) {
                SmallStatCard(
                    label: "保护",
                    value: data.hasAlarms ? "\(data.alarms.count)项异常" : "正常",
                    valueColor: data.hasAlarms ? .red : .green
                )
            }
            .buttonStyle(.plain)
        }
    }
}

private struct SmallStatCard: View {
    let label: String
    let value: String
    var valueColor: Color = .primary

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 2)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - 实时功率迷你趋势图（Swift Charts，有 >=2 个实时点时展示）
struct PowerTrendCard: View {
    let samples: [PowerSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("实时功率趋势")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if let last = samples.last {
                    let sign = last.powerW > 5 ? "充 " : (last.powerW < -5 ? "放 " : "")
                    Text("\(sign)\(String(format: "%.0f W", abs(last.powerW)))")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(last.powerW > 5 ? .blue : (last.powerW < -5 ? .orange : .secondary))
                }
            }

            Chart(samples) { item in
                let absW = abs(item.powerW)
                AreaMark(
                    x: .value("时间", item.time),
                    y: .value("功率", absW)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color.blue.opacity(0.28), Color.blue.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("时间", item.time),
                    y: .value("功率", absW)
                )
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 2))
                .foregroundStyle(.blue)
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                    AxisValueLabel {
                        if let w = value.as(Double.self) {
                            Text(w >= 1000 ? String(format: "%.1fk", w / 1000) : String(format: "%.0fW", w))
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: 82)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - 底部电池健康摘要
struct BatteryFooterCard: View {
    let data: BmsData

    var body: some View {
        HStack {
            FooterItem(title: "循环", value: "\(data.cycleCount)次")
            Divider().frame(height: 22)
            FooterItem(title: "健康度", value: String(format: "%.0f%%", data.soh))
            Divider().frame(height: 22)
            FooterItem(title: "累计放电", value: String(format: "%.0fAh", data.cycleCapacityAh))
            Divider().frame(height: 22)
            FooterItem(title: "运行", value: data.formattedUptime)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

private struct FooterItem: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 公共温度格式化
func formatTemp(_ temp: Double?) -> String {
    guard let t = temp else { return "--" }
    return String(format: "%.1f", t)
}

func formatTempWithUnit(_ temp: Double?) -> String {
    guard let t = temp else { return "--" }
    return String(format: "%.1f°C", t)
}
