import SwiftUI
import MapKit
import Charts

// MARK: - 首页顶部骑行录制控制条（B 方案：支持锁屏揣兜记录）
struct ActiveTripBar: View {
    @ObservedObject var vm: BmsViewModel
    let onOpenManualCalibration: () -> Void

    var body: some View {
        if let active = vm.tripManager.activeTrip {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(.red)
                        .frame(width: 8, height: 8)
                    Text("骑行记录中")
                        .font(.subheadline.weight(.semibold))
                    Text(active.startTime, style: .timer)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("结束") {
                        vm.stopTrip()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    LiveTripMetric(title: "里程", value: String(format: "%.2f km", active.distanceKm))
                    LiveTripMetric(title: "车速", value: String(format: "%.0f km/h", active.currentSpeedKmh))
                    LiveTripMetric(title: "耗电", value: String(format: "%.2f Ah", active.consumedAh))
                    LiveTripMetric(
                        title: "能耗",
                        value: active.liveWhPerKm.map { String(format: "%.1f", $0) } ?? "--",
                        unit: active.liveWhPerKm == nil ? "" : "Wh/km"
                    )
                }

                if let hint = vm.tripManager.locationHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .background(Color.blue.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.blue.opacity(0.30), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16))
        } else {
            HStack(spacing: 10) {
                Button {
                    vm.startTrip()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "record.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("开始骑行记录")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("支持锁屏揣兜 · 自动统计能耗与轨迹")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.plain)

                Button {
                    onOpenManualCalibration()
                } label: {
                    Text("补录")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }
}

private struct LiveTripMetric: View {
    let title: String
    let value: String
    var unit: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Tab 2：行程与长期续航模型页（九号/小牛风格）
struct TripsTabView: View {
    @ObservedObject var vm: BmsViewModel
    @State private var showManualSheet = false

    private var currentEstimate: RangeEstimate? {
        guard let d = vm.data else { return nil }
        return vm.rangeEstimate(for: d)
    }

    var body: some View {
        NavigationStack {
            List {
                // 顶部：长期能耗与温度分桶续航模型汇总卡
                Section {
                    RangeModelSummaryCard(
                        estimate: currentEstimate,
                        zoneStats: vm.tripManager.zoneStats(),
                        totalTrips: vm.tripManager.trips.count,
                        totalKm: vm.tripManager.trips.reduce(0) { $0 + $1.distanceKm }
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                // 进行中的行程入口
                if vm.tripManager.activeTrip != nil {
                    Section {
                        ActiveTripBar(vm: vm) { showManualSheet = true }
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            .listRowBackground(Color.clear)
                    }
                }

                // 历史行程时间线
                Section {
                    if vm.tripManager.trips.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "road.lanes")
                                .font(.system(size: 32))
                                .foregroundStyle(.secondary)
                            Text("还没有行程记录")
                                .font(.subheadline.weight(.medium))
                            Text("在「仪表」页点击开始骑行，或点右上角「+ 补录」输入车表里程与电量变化，跑满 3 km 后即可自动学习你的真实续航。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                showManualSheet = true
                            } label: {
                                Label("手动补录一趟校准", systemImage: "plus.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                    } else {
                        ForEach(vm.tripManager.trips) { trip in
                            NavigationLink {
                                TripDetailView(trip: trip, tripManager: vm.tripManager)
                            } label: {
                                TripRowCard(trip: trip)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    vm.tripManager.deleteTrip(id: trip.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }

                                Button {
                                    vm.tripManager.toggleIncludeInStats(id: trip.id)
                                } label: {
                                    Label(
                                        trip.includeInStats ? "排除统计" : "计入统计",
                                        systemImage: trip.includeInStats ? "eye.slash" : "checkmark.circle"
                                    )
                                }
                                .tint(trip.includeInStats ? .orange : .green)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("行程时间线")
                        Spacer()
                        if !vm.tripManager.trips.isEmpty {
                            Text("左滑可排除异常行程")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textCase(nil)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("行程与续航")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showManualSheet = true
                    } label: {
                        Label("补录", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showManualSheet) {
                ManualCalibrationSheet(vm: vm)
            }
        }
    }
}

// MARK: - 长期能耗与温区模型汇总卡
private struct RangeModelSummaryCard: View {
    let estimate: RangeEstimate?
    let zoneStats: [ZoneStat]
    let totalTrips: Int
    let totalKm: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("续航学习模型")
                            .font(.subheadline.weight(.semibold))
                        if let est = estimate {
                            Text(est.confidenceLabel)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(est.isLearned ? .green : .orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((est.isLearned ? Color.green : Color.orange).opacity(0.14))
                                .clipShape(Capsule())
                        }
                    }
                    Text(String(format: "已记录 %d 趟 · 共 %.1f km", totalTrips, totalKm))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let est = estimate {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.0f km", est.estimatedFullRangeKm))
                            .font(.title3.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.green)
                        Text("推算满电续航")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let est = estimate {
                // 置信度进度条（40 km 满格）
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(est.isLearned ? Color.green : Color.orange)
                                .frame(width: max(geo.size.width * est.confidenceProgress, est.sampleDistanceKm > 0 ? 8 : 0))
                        }
                    }
                    .frame(height: 6)
                    HStack {
                        Text(est.isLearned
                             ? String(format: "当前有效样本 %.1f km（%d 趟）", est.sampleDistanceKm, est.sampleTripCount)
                             : String(format: "再累计 %.1f km 即可自动切换为实测续航", max(3.0 - est.sampleDistanceKm, 0)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let wh = est.whPerKm {
                            Text(String(format: "%.1f Wh/km", wh))
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }

            Divider()

            // 三温区实测能耗对比（低温 / 常温 / 高温）
            HStack(spacing: 8) {
                ForEach(zoneStats) { stat in
                    let isCurrent = estimate?.activeZone == stat.zone
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 3) {
                            Image(systemName: stat.zone.symbolName)
                                .font(.system(size: 10))
                                .foregroundStyle(zoneColor(stat.zone))
                            Text(stat.zone.label)
                                .font(.caption2.weight(.semibold))
                            Spacer(minLength: 0)
                            Text(stat.zone.rangeHint)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }

                        if let wh = stat.whPerKm {
                            Text(String(format: "%.1f", wh))
                                .font(.subheadline.weight(.bold))
                                .monospacedDigit()
                            Text(String(format: "Wh/km · %.0fkm", stat.sampleDistanceKm))
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("--")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("暂无样本")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isCurrent ? zoneColor(stat.zone).opacity(0.11) : Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isCurrent ? zoneColor(stat.zone).opacity(0.35) : Color.clear, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func zoneColor(_ z: TempZone) -> Color {
        switch z {
        case .cold: return .cyan
        case .mild: return .green
        case .warm: return .orange
        }
    }
}

// MARK: - 行程列表单条卡片
private struct TripRowCard: View {
    let trip: TripRecord

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(Self.dateFmt.string(from: trip.startTime))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Text(trip.source.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(trip.source == .gps ? .blue : .purple)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((trip.source == .gps ? Color.blue : Color.purple).opacity(0.12))
                    .clipShape(Capsule())

                Label(trip.tempZone.label, systemImage: trip.tempZone.symbolName)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                Spacer()

                if !trip.includeInStats {
                    Text("不计统计")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }

            HStack(alignment: .firstTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(String(format: "%.2f", trip.distanceKm))
                        .font(.title2.weight(.bold))
                        .monospacedDigit()
                    Text("km")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.1f Wh/km", trip.whPerKm))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.green)
                    Text(String(format: "消耗 %.2f Ah (%.0f%% → %.0f%%)", trip.consumedAh, trip.startSoc, trip.endSoc))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if trip.source == .gps || trip.note != nil {
                HStack(spacing: 10) {
                    if trip.source == .gps {
                        Label(trip.formattedDuration, systemImage: "clock")
                        Label(String(format: "均速 %.1f", trip.avgSpeedKmh), systemImage: "speedometer")
                        if let t = trip.avgBatteryTempC {
                            Label(String(format: "%.0f°C", t), systemImage: "thermometer.medium")
                        }
                    }
                    if let note = trip.note {
                        Text(note).lineLimit(1)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .opacity(trip.includeInStats ? 1.0 : 0.65)
    }
}

// MARK: - 单条行程详情页（原生 Apple MapKit 轨迹地图 + 速度/功率曲线）
struct TripDetailView: View {
    let trip: TripRecord
    @ObservedObject var tripManager: TripManager

    private var liveTrip: TripRecord {
        tripManager.trips.first(where: { $0.id == trip.id }) ?? trip
    }

    private var coordinates: [CLLocationCoordinate2D] {
        liveTrip.track.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // 原生 MapKit 轨迹地图（仅 GPS 行程且至少 2 个轨迹点时显示）
                if coordinates.count >= 2 {
                    Map {
                        MapPolyline(coordinates: coordinates)
                            .stroke(.blue, lineWidth: 4)
                        if let first = coordinates.first {
                            Annotation("起点", coordinate: first) {
                                Circle()
                                    .fill(.green)
                                    .frame(width: 12, height: 12)
                                    .overlay(Circle().stroke(.white, lineWidth: 2))
                            }
                        }
                        if let last = coordinates.last {
                            Annotation("终点", coordinate: last) {
                                Circle()
                                    .fill(.red)
                                    .frame(width: 12, height: 12)
                                    .overlay(Circle().stroke(.white, lineWidth: 2))
                            }
                        }
                    }
                    .mapStyle(.standard)
                    .frame(height: 230)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }

                // 核心 4 格指标
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    DetailMetricBox(title: "行驶里程", value: String(format: "%.2f km", liveTrip.distanceKm))
                    DetailMetricBox(title: "平均能耗", value: String(format: "%.1f Wh/km", liveTrip.whPerKm), tint: .green)
                    DetailMetricBox(
                        title: "消耗电量",
                        value: String(format: "%.2f Ah", liveTrip.consumedAh),
                        sub: String(format: "%.0f Wh", liveTrip.consumedWh)
                    )
                    DetailMetricBox(
                        title: "电量变化",
                        value: String(format: "%.0f%% → %.0f%%", liveTrip.startSoc, liveTrip.endSoc),
                        sub: String(format: "%.3f Ah/km", liveTrip.ahPerKm)
                    )
                    if liveTrip.source == .gps {
                        DetailMetricBox(title: "骑行时长", value: liveTrip.formattedDuration)
                        DetailMetricBox(
                            title: "速度",
                            value: String(format: "均 %.1f km/h", liveTrip.avgSpeedKmh),
                            sub: String(format: "极速 %.1f km/h", liveTrip.maxSpeedKmh)
                        )
                    }
                    DetailMetricBox(
                        title: "电池均温",
                        value: liveTrip.avgBatteryTempC.map { String(format: "%.1f °C", $0) } ?? "--",
                        sub: "\(liveTrip.tempZone.label)区"
                    )
                    if liveTrip.peakPowerW > 0 {
                        DetailMetricBox(
                            title: "峰值输出",
                            value: liveTrip.peakPowerW >= 1000
                                ? String(format: "%.2f kW", liveTrip.peakPowerW / 1000)
                                : String(format: "%.0f W", liveTrip.peakPowerW)
                        )
                    }
                }

                // 速度与功率变化曲线
                if liveTrip.track.count >= 3 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("速度变化曲线 (km/h)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Chart(liveTrip.track) { pt in
                            AreaMark(
                                x: .value("时间", pt.timestamp),
                                y: .value("速度", pt.speedKmh)
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(Color.blue.opacity(0.18))
                            LineMark(
                                x: .value("时间", pt.timestamp),
                                y: .value("速度", pt.speedKmh)
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(.blue)
                        }
                        .chartXAxis(.hidden)
                        .frame(height: 110)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }

                // 计入/排除续航模型开关
                VStack(spacing: 0) {
                    Toggle(isOn: Binding(
                        get: { liveTrip.includeInStats },
                        set: { _ in tripManager.toggleIncludeInStats(id: liveTrip.id) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("计入长期续航统计")
                                .font(.subheadline.weight(.medium))
                            Text("如果本趟载重、爬长坡或数据异常，可关闭以防拉偏预估续航")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(liveTrip.source == .gps ? "骑行详情" : "手动校准记录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DetailMetricBox: View {
    let title: String
    let value: String
    var sub: String = ""
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .minimumScaleFactor(0.8)
                .lineLimit(1)
            if !sub.isEmpty {
                Text(sub)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - C 方案：手动补录里程校准弹窗
struct ManualCalibrationSheet: View {
    @ObservedObject var vm: BmsViewModel
    @Environment(\.dismiss) private var dismiss

    enum InputMode: String, CaseIterable, Identifiable {
        case byAh = "按消耗 Ah"
        case bySoc = "按电量 %"
        var id: String { rawValue }
    }

    @State private var mode: InputMode = .byAh
    @State private var distanceText: String = ""
    @State private var consumedAhText: String = ""
    @State private var startSocText: String = ""
    @State private var endSocText: String = ""
    @State private var noteText: String = ""
    @FocusState private var focused: Bool

    private var previewAhPerKm: Double? {
        guard let dist = Double(distanceText), dist >= 0.3,
              let ah = resolvedConsumedAh, ah > 0.02 else { return nil }
        return ah / dist
    }

    private var resolvedConsumedAh: Double? {
        if mode == .byAh {
            return Double(consumedAhText)
        } else {
            guard let s = Double(startSocText), let e = Double(endSocText), s > e else { return nil }
            let nominal = vm.data?.nominalAh ?? vm.tripManager.lastAnchor?.nominalAh ?? 0
            guard nominal > 0 else { return nil }
            return nominal * ((s - e) / 100.0)
        }
    }

    private var canSave: Bool {
        guard let dist = Double(distanceText), dist >= 0.3,
              let ah = resolvedConsumedAh, ah > 0.02 else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("本次行驶里程")
                        Spacer()
                        TextField("如 28.5", text: $distanceText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focused)
                            .frame(width: 100)
                        Text("km").foregroundStyle(.secondary)
                    }

                    Picker("电量口径", selection: $mode) {
                        ForEach(InputMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .byAh {
                        HStack {
                            Text("消耗容量")
                            Spacer()
                            TextField("如 12.5", text: $consumedAhText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focused)
                                .frame(width: 100)
                            Text("Ah").foregroundStyle(.secondary)
                        }
                    } else {
                        HStack {
                            Text("出发电量")
                            Spacer()
                            TextField("100", text: $startSocText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focused)
                                .frame(width: 80)
                            Text("%").foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("当前电量")
                            Spacer()
                            TextField("60", text: $endSocText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focused)
                                .frame(width: 80)
                            Text("%").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("车表里程补录校准")
                } footer: {
                    if let anchor = vm.tripManager.lastAnchor, let cur = vm.data {
                        let diff = max(anchor.remainAh - cur.remainAh, 0)
                        Text(String(format: "已自动参考上次基准锚点（%.0f%% / %.1f Ah）至当前（%.0f%% / %.1f Ah），自动推算耗电 %.2f Ah。", anchor.soc, anchor.remainAh, cur.soc, cur.remainAh, diff))
                    } else {
                        Text("输入车头仪表盘跑过的里程与电量消耗，立刻参与当前电池温区的长期续航学习。")
                    }
                }

                if let rate = previewAhPerKm {
                    let v = vm.data?.totalVoltage ?? vm.tripManager.lastAnchor?.totalVoltage ?? 72.0
                    let nom = vm.data?.nominalAh ?? vm.tripManager.lastAnchor?.nominalAh ?? 0
                    Section("校准预览") {
                        LabeledContent("折算能耗", value: String(format: "%.1f Wh/km (%.3f Ah/km)", rate * v, rate))
                        if nom > 0 {
                            LabeledContent("对应满电续航", value: String(format: "约 %.0f km", nom / rate))
                        }
                    }
                }

                Section("备注（可选）") {
                    TextField("如：早晚通勤 / 双载", text: $noteText)
                        .focused($focused)
                }

                if vm.data != nil {
                    Section {
                        Button("将当前电量设为新基准锚点") {
                            vm.tripManager.resetAnchorToCurrent()
                            prefillFromAnchor()
                        }
                    }
                }
            }
            .navigationTitle("手动补录校准")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                prefillFromAnchor()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save()
                        dismiss()
                    }
                    .disabled(!canSave)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focused = false }
                }
            }
        }
    }

    private func prefillFromAnchor() {
        guard let cur = vm.data else { return }
        endSocText = String(format: "%.0f", cur.soc)
        if let anchor = vm.tripManager.lastAnchor {
            startSocText = String(format: "%.0f", anchor.soc)
            let diff = max(anchor.remainAh - cur.remainAh, 0)
            if diff > 0.05 {
                consumedAhText = String(format: "%.2f", diff)
            }
        } else {
            startSocText = "100"
        }
    }

    private func save() {
        guard let dist = Double(distanceText),
              let ah = resolvedConsumedAh else { return }
        let startSoc = Double(startSocText) ?? vm.tripManager.lastAnchor?.soc ?? 100
        let endSoc = Double(endSocText) ?? vm.data?.soc ?? 0
        let v = vm.data?.totalVoltage ?? vm.tripManager.lastAnchor?.totalVoltage ?? 72.0
        let temp = vm.tripManager.batteryTemperature(from: vm.data) ?? vm.tripManager.lastAnchor?.batteryTempC

        vm.tripManager.addManualCalibration(
            distanceKm: dist,
            consumedAh: ah,
            startSoc: startSoc,
            endSoc: endSoc,
            voltage: v,
            batteryTempC: temp,
            note: noteText
        )
    }
}
