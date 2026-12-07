import SwiftUI

struct ContentView: View {
    @StateObject private var vm = BmsViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var selectedTab: Int = 0
    @State private var showCells = false
    @State private var showDevices = false
    @State private var showSettings = false
    @State private var showManualCalibration = false
    @State private var showAlarmAlert = false

    var body: some View {
        Group {
            if verticalSizeClass == .compact, let d = vm.data {
                NavigationStack {
                    LandscapeDashboard(
                        data: d,
                        vm: vm,
                        onShowCells: { showCells = true }
                    )
                    .background(Color(.systemGroupedBackground))
                    .navigationTitle(vm.currentDeviceTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            ConnectionStatusPill(vm: vm) { showDevices = true }
                        }
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            topTrailingButtons
                        }
                    }
                }
            } else {
                TabView(selection: $selectedTab) {
                    dashboardTab
                        .tabItem {
                            Label("仪表", systemImage: "gauge.with.dots.needle.67percent")
                        }
                        .tag(0)

                    TripsTabView(vm: vm)
                        .tabItem {
                            Label("行程", systemImage: "map.fill")
                        }
                        .tag(1)
                }
            }
        }
        .sheet(isPresented: $showCells) {
            if let d = vm.data {
                CellsSheet(data: d)
            }
        }
        .sheet(isPresented: $showDevices) {
            DeviceManagerSheet(vm: vm)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(vm: vm)
        }
        .sheet(isPresented: $showManualCalibration) {
            ManualCalibrationSheet(vm: vm)
        }
        .alert("保护板状态", isPresented: $showAlarmAlert) {
            Button("知道了", role: .cancel) {}
        } message: {
            if let d = vm.data, d.hasAlarms {
                Text(d.alarms.joined(separator: "\n"))
            } else {
                Text("保护板各项指标正常，未触发过压、欠压、过流或过温保护。")
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                vm.handleScenePhase(isActive: true)
            case .background:
                vm.handleScenePhase(isActive: false)
            default:
                break
            }
        }
    }

    // MARK: - Tab 1：仪表盘

    private var dashboardTab: some View {
        NavigationStack {
            portraitContent
                .background(Color(.systemGroupedBackground))
                .navigationTitle(vm.currentDeviceTitle)
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        ConnectionStatusPill(vm: vm) {
                            showDevices = true
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        topTrailingButtons
                    }
                }
        }
    }

    @ViewBuilder
    private var topTrailingButtons: some View {
        Button {
            vm.toggleKeepScreenOn()
        } label: {
            Image(systemName: vm.keepScreenOn ? "sun.max.fill" : "sun.max")
                .foregroundStyle(vm.keepScreenOn ? .orange : .primary)
        }
        .accessibilityLabel(vm.keepScreenOn ? "关闭屏幕常亮" : "开启屏幕常亮")

        Button {
            showSettings = true
        } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("设置")
    }

    private var portraitContent: some View {
        ScrollView {
            VStack(spacing: 12) {
                if let d = vm.data {
                    ConnectionBanner(vm: vm) { showDevices = true }

                    if d.hasAlarms {
                        AlarmBanner(alarms: d.alarms)
                    }

                    ActiveTripBar(vm: vm) {
                        showManualCalibration = true
                    }

                    HeroCard(
                        data: d,
                        estimate: vm.rangeEstimate(for: d),
                        isLive: vm.isLiveData
                    ) {
                        showSettings = true
                    }

                    CoreMetricsGrid(data: d) {
                        showCells = true
                    }

                    TempAndProtectionRow(data: d) {
                        showAlarmAlert = true
                    }

                    if vm.powerHistory.count >= 2 {
                        PowerTrendCard(samples: vm.powerHistory)
                    }

                    BatteryFooterCard(data: d)
                } else {
                    EmptyConnectView(vm: vm) {
                        showSettings = true
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .refreshable {
            if vm.ble.lastDeviceId != nil && !vm.isStreaming {
                vm.reconnectLast()
            } else if !vm.isStreaming {
                vm.startScan()
            }
        }
    }
}

// MARK: - 导航栏实时连接状态胶囊（点按打开设备管理）
private struct ConnectionStatusPill: View {
    @ObservedObject var vm: BmsViewModel
    let onTap: () -> Void

    private var dotColor: Color {
        switch vm.connectionState {
        case .streaming: return .green
        case .connected, .connecting, .reconnecting, .scanning: return .orange
        case .authFailed, .failed, .bluetoothUnavailable: return .red
        case .disconnected: return .secondary
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(vm.statusShortText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 首次使用/无缓存时的引导扫描面板
private struct EmptyConnectView: View {
    @ObservedObject var vm: BmsViewModel
    let onOpenSettings: () -> Void

    private var cardHeadline: String {
        switch vm.connectionState {
        case .scanning: return "正在搜索附近的极空保护板…"
        case .connecting, .reconnecting: return "正在连接保护板…"
        case .connected: return "已连接，等待保护板回传数据…"
        default: return "连接极空 BMS 保护板"
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 12) {
                if vm.connectionState.isBusy || vm.connectionState.isConnectedLike {
                    ProgressView()
                        .controlSize(.large)
                        .padding(.vertical, 6)
                } else {
                    Image(systemName: "bolt.batteryblock.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(.green)
                }

                Text(cardHeadline)
                    .font(.headline)

                Text(vm.statusDetailText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if !vm.diagnosticText.isEmpty {
                    Text(vm.diagnosticText)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(Capsule())
                }

                HStack(spacing: 10) {
                    if vm.isScanning {
                        Button("停止扫描") { vm.stopScan() }
                            .buttonStyle(.bordered)
                    } else if vm.connectionState.isBusy || vm.connectionState.isConnectedLike {
                        Button("取消连接", role: .destructive) { vm.disconnect() }
                            .buttonStyle(.bordered)
                    } else {
                        Button {
                            vm.startScan()
                        } label: {
                            Label("扫描附近设备", systemImage: "magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if vm.isAuthFailed {
                        Button("改密码") { onOpenSettings() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 4)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18))

            if !vm.savedDevices.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("常用设备")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(vm.savedDevices) { dev in
                        Button {
                            vm.connect(dev.id, name: dev.displayName)
                        } label: {
                            HStack {
                                Image(systemName: "clock.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.displayName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("点击快速直连")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("连接")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.blue)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        if dev.id != vm.savedDevices.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }

            if !vm.devices.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("发现附近设备 (\(vm.devices.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(vm.devices) { dev in
                        Button {
                            vm.connect(dev.id, name: dev.name)
                        } label: {
                            HStack(spacing: 10) {
                                SignalBars(rssi: dev.rssi)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("\(dev.rssi) dBm")
                                        .font(.caption2)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("连接")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.blue)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        if dev.id != vm.devices.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
        }
    }
}

// MARK: - 横屏大字骑行仪表盘（含实时车速/里程）
private struct LandscapeDashboard: View {
    let data: BmsData
    @ObservedObject var vm: BmsViewModel
    let onShowCells: () -> Void

    private var powerText: String {
        let w = data.absPowerW
        return w >= 1000 ? String(format: "%.2f kW", w / 1000.0) : String(format: "%.0f W", w)
    }

    var body: some View {
        let est = vm.rangeEstimate(for: data)
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.0f", data.soc))
                        .font(.system(size: 62, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(vm.isLiveData ? (data.soc <= 20 ? .red : .green) : .secondary)
                    Text("%")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.1f", est.rangeKm))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text("km")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if est.isLearned {
                        Text(est.activeZone.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }

                Spacer(minLength: 0)

                if let active = vm.tripManager.activeTrip {
                    HStack(spacing: 8) {
                        Text(String(format: "本次 %.2f km · %.0f km/h", active.distanceKm, active.currentSpeedKmh))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.blue)
                        Button("结束") { vm.stopTrip() }
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .controlSize(.mini)
                    }
                } else if data.hasAlarms {
                    Label("\(data.alarms.count)项保护告警", systemImage: "exclamationmark.octagon.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                } else {
                    Button {
                        vm.startTrip()
                    } label: {
                        Label("开始骑行记录", systemImage: "record.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18))

            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    LandscapeTile(
                        title: data.charging ? "充电功率" : "实时功率",
                        value: powerText,
                        tint: data.charging ? .blue : (data.discharging ? .orange : .primary)
                    )
                    LandscapeTile(
                        title: vm.tripManager.activeTrip != nil ? "当前车速" : "电流",
                        value: vm.tripManager.activeTrip.map { String(format: "%.0f km/h", $0.currentSpeedKmh) }
                            ?? String(format: "%.1f A", abs(data.current)),
                        tint: vm.tripManager.activeTrip != nil ? .blue : (data.charging ? .blue : (data.discharging ? .orange : .primary))
                    )
                }
                HStack(spacing: 10) {
                    LandscapeTile(
                        title: "总电压",
                        value: String(format: "%.2f V", data.totalVoltage),
                        tint: .primary
                    )
                    Button(action: onShowCells) {
                        LandscapeTile(
                            title: "最大压差 ›",
                            value: "\(data.deltaMv) mV",
                            tint: data.deltaMv >= 40 ? .red : (data.deltaMv >= 15 ? .orange : .green)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(14)
    }
}

private struct LandscapeTile: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(tint)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
