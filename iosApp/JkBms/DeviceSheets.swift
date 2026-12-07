import SwiftUI

// MARK: - 升级版电芯详情弹窗（支持电压/线阻切换、排序、相对电压微柱状条、深色模式自适应）
struct CellsSheet: View {
    let data: BmsData
    @Environment(\.dismiss) private var dismiss
    @State private var displayMode: DisplayMode = .voltage
    @State private var sortByVoltage = false

    enum DisplayMode: String, CaseIterable, Identifiable {
        case voltage = "单体电压"
        case resistance = "连接线阻"
        var id: String { rawValue }
    }

    private var orderedIndices: [Int] {
        let indices = Array(0..<data.cellCount)
        guard sortByVoltage else { return indices }
        return indices.sorted { data.cellVoltages[$0] < data.cellVoltages[$1] }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // 顶部极值与压差汇总卡
                    HStack(spacing: 12) {
                        SummaryChip(
                            title: "最高 C\(data.maxCellIndex)",
                            value: String(format: "%.3f V", data.maxCell),
                            tint: .green
                        )
                        SummaryChip(
                            title: "最低 C\(data.minCellIndex)",
                            value: String(format: "%.3f V", data.minCell),
                            tint: .red
                        )
                        SummaryChip(
                            title: "压差",
                            value: "\(data.deltaMv) mV",
                            tint: data.deltaMv >= 40 ? .red : (data.deltaMv >= 15 ? .orange : .blue)
                        )
                    }

                    // 切换器与排序控制
                    HStack {
                        Picker("模式", selection: $displayMode) {
                            ForEach(DisplayMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                sortByVoltage.toggle()
                            }
                        } label: {
                            Label(sortByVoltage ? "按电压" : "按串号", systemImage: "arrow.up.arrow.down")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    // 主动均衡状态栏
                    if data.balanceAction.isActive {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.left.arrow.right.circle.fill")
                                .foregroundStyle(.purple)
                            Text("\(data.balanceAction.label)中 · 电流 \(String(format: "%.2f A", abs(data.balanceCurrent)))")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.purple.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    // 4 列电芯网格
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                        ForEach(orderedIndices, id: \.self) { i in
                            let res = i < data.cellResistances.count ? data.cellResistances[i] : 0
                            CellDetailTile(
                                index: i,
                                voltage: data.cellVoltages[i],
                                resistanceOhm: res,
                                maxV: data.maxCell,
                                minV: data.minCell,
                                wireWarning: data.hasWireWarning(at: i),
                                mode: displayMode
                            )
                        }
                    }

                    Text("共 \(data.cellCount) 串 · 平均 \(String(format: "%.3f V", data.avgCell))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("电芯详情 (\(data.cellCount)S)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct SummaryChip: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct CellDetailTile: View {
    let index: Int
    let voltage: Double
    let resistanceOhm: Double
    let maxV: Double
    let minV: Double
    let wireWarning: Bool
    let mode: CellsSheet.DisplayMode

    private var isMax: Bool { voltage >= maxV - 0.0005 && maxV > minV }
    private var isMin: Bool { voltage <= minV + 0.0005 && maxV > minV }

    /// 归一化到 0.15...1.0，使压差分布一目了然
    private var barRatio: Double {
        let span = maxV - minV
        guard span > 0.001 else { return 0.6 }
        let norm = (voltage - minV) / span
        return 0.18 + norm * 0.82
    }

    private var accentColor: Color {
        if wireWarning { return .orange }
        if isMax { return .green }
        if isMin { return .red }
        return .blue
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 2) {
                Text("C\(index + 1)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isMax ? .green : (isMin ? .red : .secondary))
                if wireWarning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.orange)
                }
            }

            if mode == .voltage {
                Text(String(format: "%.3f", voltage))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isMax ? .green : (isMin ? .red : .primary))
            } else {
                Text(String(format: "%.0f mΩ", resistanceOhm * 1000))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(wireWarning ? .orange : .primary)
            }

            // 相对电压微柱状条
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(accentColor.opacity(0.75))
                        .frame(width: geo.size.width * barRatio)
                }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 7)
        .padding(.vertical, 8)
        .background(
            isMax ? Color.green.opacity(0.14) :
            (isMin ? Color.red.opacity(0.14) : Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isMax ? Color.green.opacity(0.35) :
                    (isMin ? Color.red.opacity(0.35) : Color.clear),
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 设备连接与管理弹窗
struct DeviceManagerSheet: View {
    @ObservedObject var vm: BmsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var renamingDevice: SavedDevice?
    @State private var aliasDraft = ""

    var body: some View {
        NavigationStack {
            List {
                // 当前连接状态区
                Section("当前状态") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(vm.currentDeviceTitle)
                                .font(.headline)
                            Text(vm.statusDetailText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if vm.connectionState.isConnectedLike || vm.connectionState.isBusy {
                            Button("断开", role: .destructive) {
                                vm.disconnect()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if !vm.lastConnectTiming.isEmpty {
                        LabeledContent("本次连接耗时") {
                            Text(vm.lastConnectTiming)
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    if vm.isStreaming {
                        if let info = vm.deviceInfo {
                            LabeledContent("型号", value: info.vendorId.isEmpty ? info.deviceName : info.vendorId)
                            LabeledContent("硬件版本", value: info.hardwareVersion.isEmpty ? "--" : info.hardwareVersion)
                            LabeledContent("软件版本", value: info.softwareVersion.isEmpty ? "--" : info.softwareVersion)
                        } else {
                            Button {
                                vm.requestDeviceInfo()
                            } label: {
                                Label("读取保护板固件信息（会轻响一声）", systemImage: "cpu")
                                    .font(.subheadline)
                            }
                        }
                    }
                }

                // 已记住的设备（支持一键重连、重命名、左滑删除）
                if !vm.savedDevices.isEmpty {
                    Section("常用设备（左滑可删除）") {
                        ForEach(vm.savedDevices) { dev in
                            HStack {
                                Button {
                                    vm.connect(dev.id, name: dev.displayName)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(dev.displayName)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        if dev.alias != nil {
                                            Text(dev.bleName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    renamingDevice = dev
                                    aliasDraft = dev.alias ?? ""
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .padding(.trailing, 8)

                                Button("连接") {
                                    vm.connect(dev.id, name: dev.displayName)
                                    dismiss()
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                vm.removeSavedDevice(id: vm.savedDevices[idx].id)
                            }
                        }
                    }
                }

                // 扫描附近设备
                Section {
                    HStack {
                        if vm.isScanning {
                            ProgressView().controlSize(.small)
                            Text("正在扫描附近设备…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("停止") { vm.stopScan() }
                                .font(.caption.weight(.medium))
                        } else {
                            Button {
                                vm.startScan()
                            } label: {
                                Label("扫描附近极空 BMS", systemImage: "dot.radiowaves.left.and.right")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                    }

                    ForEach(vm.devices) { dev in
                        Button {
                            vm.connect(dev.id, name: dev.name)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                SignalBars(rssi: dev.rssi)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(dev.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        if dev.hasJkService {
                                            Text("JK")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.green)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.15))
                                                .clipShape(Capsule())
                                        }
                                    }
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
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("附近设备")
                } footer: {
                    Text("极空保护板同一时间只允许 1 个蓝牙连接。如扫描不到，请确认官方 App 未在后台占用，或尝试在设置中开启「扫描全部蓝牙设备」。")
                }
            }
            .navigationTitle("设备连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("修改设备别名", isPresented: Binding(
                get: { renamingDevice != nil },
                set: { if !$0 { renamingDevice = nil } }
            )) {
                TextField("如：电摩主电池", text: $aliasDraft)
                Button("取消", role: .cancel) { renamingDevice = nil }
                Button("保存") {
                    if let d = renamingDevice {
                        vm.renameSavedDevice(id: d.id, alias: aliasDraft)
                    }
                    renamingDevice = nil
                }
            }
        }
    }
}

/// 蓝牙信号强度格数图标
struct SignalBars: View {
    let rssi: Int

    private var level: Int {
        if rssi >= -60 { return 4 }
        if rssi >= -72 { return 3 }
        if rssi >= -85 { return 2 }
        return 1
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i <= level ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 3, height: CGFloat(4 + i * 3))
            }
        }
        .frame(width: 18, height: 16, alignment: .bottom)
    }
}

// MARK: - 设置弹窗（续航预设、屏幕常亮、BLE 连接策略）
struct SettingsSheet: View {
    @ObservedObject var vm: BmsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var rangeText: String
    @State private var passwordText: String
    @FocusState private var focusedField: Field?

    private enum Field { case range, password }
    private let quickRanges = [50, 80, 100, 120, 150, 200]

    init(vm: BmsViewModel) {
        self.vm = vm
        _rangeText = State(initialValue: String(Int(vm.fullRangeKm)))
        _passwordText = State(initialValue: vm.password)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("满电续航")
                        Spacer()
                        TextField("100", text: $rangeText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focusedField, equals: .range)
                            .frame(width: 90)
                        Text("km").foregroundStyle(.secondary)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(quickRanges, id: \.self) { km in
                                Button("\(km) km") {
                                    rangeText = "\(km)"
                                    vm.setFullRange(Double(km))
                                }
                                .font(.caption.weight(.medium))
                                .buttonStyle(.bordered)
                                .tint(Int(vm.fullRangeKm) == km ? .blue : .secondary)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("续航估算")
                } footer: {
                    Text("按当前 SOC% 线性估算剩余里程，点击快捷值或自定义输入。")
                }

                Section("显示与骑行") {
                    Toggle("保持屏幕常亮", isOn: Binding(
                        get: { vm.keepScreenOn },
                        set: { vm.setKeepScreenOn($0) }
                    ))
                }

                Section {
                    Toggle("扫描全部蓝牙设备（兼容旧版）", isOn: Binding(
                        get: { vm.scanAllDevices },
                        set: { vm.setScanAllDevices($0) }
                    ))

                    Toggle("读取前校验蓝牙密码", isOn: Binding(
                        get: { vm.requirePasswordCheck },
                        set: { vm.setRequirePasswordCheck($0) }
                    ))

                    if vm.requirePasswordCheck {
                        HStack {
                            Text("蓝牙密码")
                            Spacer()
                            TextField("默认 1234", text: $passwordText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focusedField, equals: .password)
                                .frame(width: 110)
                        }
                    }
                } header: {
                    Text("蓝牙连接策略")
                } footer: {
                    Text("关闭「读取前校验蓝牙密码」后，连接采用 0x97+0x96 流水线握手，无需等待密码验证直接出首帧。")
                }

                if vm.data != nil {
                    Section {
                        Button("清除本地缓存快照", role: .destructive) {
                            vm.clearCachedData()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let v = Double(rangeText), v > 0 {
                            vm.setFullRange(v)
                        }
                        vm.setPassword(passwordText)
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil }
                }
            }
        }
    }
}
