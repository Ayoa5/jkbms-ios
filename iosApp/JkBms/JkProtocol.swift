import Foundation

/// JK-BMS JK02 协议编解码器
/// 支持 JK02_32S（默认，硬件 v11+）及 JK02_24S（旧版硬件 < v11），小端序 + 累加和 CRC 校验
enum JkProtocol {
    static let frameSize = 300
    static let responseHeader: [UInt8] = [0x55, 0xAA, 0xEB, 0x90]

    /// 构造 20 字节请求帧：AA 55 90 EB | cmd | 00 | value(4) | ... | counter(@16) | ... | CRC(@19)
    static func requestFrame(cmd: UInt8, counter: UInt8 = 0) -> Data {
        var f = [UInt8](repeating: 0, count: 20)
        f[0] = 0xAA; f[1] = 0x55; f[2] = 0x90; f[3] = 0xEB
        f[4] = cmd; f[5] = 0x00
        f[16] = counter
        var crc: UInt8 = 0
        for i in 0..<19 { crc = crc &+ f[i] }
        f[19] = crc
        return Data(f)
    }

    /// 校验 300 字节响应帧累加和（前 299 字节之和低 8 位 == 第 299 字节）
    static func verifyChecksum(_ frame: [UInt8]) -> Bool {
        guard frame.count >= frameSize else { return false }
        var sum: UInt8 = 0
        for i in 0..<(frameSize - 1) {
            sum = sum &+ frame[i]
        }
        return sum == frame[frameSize - 1]
    }

    /// 解析 0x02 电芯与状态帧
    static func parseCellInfo(_ frame: [UInt8], legacy24S: Bool = false) -> BmsData? {
        guard frame.count >= 210,
              frame[0] == 0x55, frame[1] == 0xAA, frame[2] == 0xEB, frame[3] == 0x90,
              frame[4] == 0x02 else { return nil }

        func u16(_ i: Int) -> Int {
            Int(frame[i]) | (Int(frame[i + 1]) << 8)
        }
        func i16(_ i: Int) -> Int {
            let v = u16(i)
            return v >= 0x8000 ? v - 0x10000 : v
        }
        func u32(_ i: Int) -> UInt32 {
            UInt32(frame[i])
                | (UInt32(frame[i + 1]) << 8)
                | (UInt32(frame[i + 2]) << 16)
                | (UInt32(frame[i + 3]) << 24)
        }
        func i32(_ i: Int) -> Int {
            Int(Int32(bitPattern: u32(i)))
        }
        /// 温度解码：单位 0.1°C；过滤未接 NTC 探头或明显无效读数（<-50°C 或 >150°C）
        func temp(_ i: Int) -> Double? {
            let raw = i16(i)
            if raw == -1000 || raw == Int(Int16.min) || raw == Int(Int16.max) { return nil }
            let val = Double(raw) / 10.0
            guard val > -50.0 && val < 150.0 else { return nil }
            return val
        }

        // 32S 相对 24S 在电芯区多 16 字节、在线阻区多 16 字节，后续字段总体偏移 +32
        let maxCells = legacy24S ? 24 : 32
        let maskOffset = legacy24S ? 54 : 70
        let resOffset = legacy24S ? 64 : 80
        let shift = legacy24S ? 0 : 32

        let enabledMask = u32(maskOffset)
        var cells: [Double] = []
        var resistances: [Double] = []
        for i in 0..<maxCells {
            let mv = u16(6 + i * 2)
            let enabled = enabledMask != 0 ? ((enabledMask >> UInt32(i)) & 1) == 1 : mv > 0
            if enabled && mv > 0 && mv < 0xFFFF {
                cells.append(Double(mv) / 1000.0)
                let resRaw = u16(resOffset + i * 2)
                resistances.append(Double(resRaw) / 1000.0)
            }
        }
        guard !cells.isEmpty else { return nil }

        var d = BmsData()
        d.cellVoltages = cells
        d.cellResistances = resistances
        d.mosTemp = temp(112 + shift)                                // 32S: 144
        d.wireResistanceWarningMask = u32(114 + shift)               // 32S: 146
        d.totalVoltage = Double(u32(118 + shift)) / 1000.0           // 32S: 150
        d.current = Double(i32(126 + shift)) / 1000.0                // 32S: 158
        d.temp1 = temp(130 + shift)                                  // 32S: 162
        d.temp2 = temp(132 + shift)                                  // 32S: 164

        // 32S 为 32 位小端告警掩码 @166..169；24S 为 16 位 @136..137
        let alarmMask: UInt32 = legacy24S ? UInt32(u16(136)) : u32(134 + shift)
        d.alarmBitmask = alarmMask
        d.alarms = decodeAlarms(alarmMask)

        d.balanceCurrent = Double(i16(138 + shift)) / 1000.0         // 32S: 170
        d.balanceAction = BalanceAction(rawValue: Int(frame[140 + shift])) ?? .off // 32S: 172
        d.soc = Double(frame[141 + shift])                           // 32S: 173
        d.remainAh = Double(u32(142 + shift)) / 1000.0               // 32S: 174
        let nominal = Double(u32(146 + shift)) / 1000.0              // 32S: 178
        d.nominalAh = nominal > 0 ? nominal : d.remainAh
        d.cycleCount = Int(u32(150 + shift))                         // 32S: 182
        d.cycleCapacityAh = Double(u32(154 + shift)) / 1000.0        // 32S: 186
        d.soh = Double(frame[158 + shift])                           // 32S: 190
        d.prechargeOn = frame[159 + shift] != 0                      // 32S: 191
        d.uptimeSeconds = u32(162 + shift)                           // 32S: 194
        d.chargingMosOn = frame[166 + shift] != 0                    // 32S: 198
        d.dischargingMosOn = frame[167 + shift] != 0                 // 32S: 199
        d.timestamp = Date()
        return d
    }

    /// 解析 0x03 设备信息帧
    static func parseDeviceInfo(_ frame: [UInt8]) -> DeviceInfo? {
        guard frame.count >= 80,
              frame[0] == 0x55, frame[1] == 0xAA, frame[2] == 0xEB, frame[3] == 0x90,
              frame[4] == 0x03 else { return nil }

        func cstr(_ start: Int, _ len: Int) -> String {
            let end = min(start + len, frame.count)
            guard start < end else { return "" }
            let raw = Array(frame[start..<end])
            let cut = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw[0..<cut], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return DeviceInfo(
            vendorId: cstr(6, 16),
            hardwareVersion: cstr(22, 8),
            softwareVersion: cstr(30, 8),
            deviceName: cstr(46, 16),
            passcode: cstr(62, 16)
        )
    }

    /// 解码 JK02 告警位掩码（小端：byte0 为 bit0..7，byte1 为 bit8..15）
    static func decodeAlarms(_ mask: UInt32) -> [String] {
        guard mask != 0 else { return [] }
        let labels: [String] = [
            "均衡线阻异常",      // bit 0
            "MOS 过温保护",      // bit 1
            "电芯串数不匹配",     // bit 2
            "电流传感器异常",     // bit 3
            "单体过压保护",      // bit 4
            "总压过压保护",      // bit 5
            "充电过流保护",      // bit 6
            "充电短路保护",      // bit 7
            "充电过温保护",      // bit 8
            "充电低温保护",      // bit 9
            "内部通信异常",      // bit 10
            "单体欠压保护",      // bit 11
            "总压欠压保护",      // bit 12
            "放电过流保护",      // bit 13
            "放电短路保护",      // bit 14
            "放电过温保护"       // bit 15
        ]
        var result: [String] = []
        for bit in 0..<labels.count {
            if ((mask >> UInt32(bit)) & 1) == 1 {
                result.append(labels[bit])
            }
        }
        // 高 16 位保留扩展告警兜底，避免漏报
        let highBits = mask >> 16
        if highBits != 0 {
            result.append(String(format: "扩展保护告警 (0x%04X)", highBits))
        }
        return result
    }
}
