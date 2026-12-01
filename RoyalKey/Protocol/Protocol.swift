import Foundation

/// 御斧 / 荣源 YC400 系列键盘的 HID 配置协议（详见仓库根目录 协议文档.md）。
/// 这里只放纯数据编码，不碰硬件，方便单元测试。
enum Proto {
    static let packetSize = 64

    enum Cmd: UInt8 {
        case reset = 0x02
        case setReportRate = 0x04
        case setProfile = 0x05
        case setKBOption = 0x06
        case setLight = 0x07
        case setSideLight = 0x08
        case setKeyMatrix = 0x09
        case setDebounce = 0x11
        case setSleep = 0x12
        /// 自制固件（tools/patch_modesrc.py）新增：读 / 设模式切换方式。原厂固件不认。
        case modeSource = 0x3A

        case getRev = 0x80
        case getBattery = 0x83
        case getReportRate = 0x84
        case getProfile = 0x85
        case getKBOption = 0x86
        case getLight = 0x87
        case getSideLight = 0x88
        case getKeyMatrix = 0x89
        case getInfo = 0x8F
        case getDebounce = 0x91
        case getSleep = 0x92
    }

    enum Checksum {
        /// byte[7] = 255 - sum(byte[0...6])
        case bit7
        /// byte[8] = 255 - sum(byte[0...7])，灯效命令用（字节 5–7 是 RGB）
        case bit8
        case none
    }

    /// 补齐到 64 字节并按规则写入校验和。
    static func packet(_ bytes: [UInt8], checksum: Checksum) -> [UInt8] {
        precondition(bytes.count <= packetSize)
        var p = bytes + [UInt8](repeating: 0, count: packetSize - bytes.count)
        switch checksum {
        case .bit7: p[7] = 255 &- UInt8(truncatingIfNeeded: p[0..<7].reduce(0) { $0 + Int($1) })
        case .bit8: p[8] = 255 &- UInt8(truncatingIfNeeded: p[0..<8].reduce(0) { $0 + Int($1) })
        case .none: break
        }
        return p
    }

    static func query(_ cmd: Cmd, _ args: [UInt8] = []) -> [UInt8] {
        packet([cmd.rawValue] + args, checksum: .bit7)
    }

    // MARK: 键位表

    /// 读：8 页 × 64 字节；写：9 页 × 56 字节（共 504 字节，最后 2 个槽位不写，和原厂一致）。
    static let matrixReadPages = 8
    static let matrixWritePages = 9
    static let matrixWriteChunk = 56
    static let matrixSize = 512

    static func matrixWritePackets(profile: UInt8, matrix: [UInt8]) -> [[UInt8]] {
        (0..<matrixWritePages).map { page in
            let header: [UInt8] = [Cmd.setKeyMatrix.rawValue, profile, 0xF8, 0x01, UInt8(page), 0, 0, 0]
            var withSum = packet(header, checksum: .bit7)
            let start = page * matrixWriteChunk
            for i in 0..<matrixWriteChunk {
                let idx = start + i
                withSum[8 + i] = idx < matrix.count ? matrix[idx] : 0
            }
            return withSum
        }
    }

    // MARK: 回报率

    static let reportRates: [(hz: Int, code: UInt8)] = [(1000, 1), (500, 2), (250, 4), (125, 8)]
}

// MARK: - 灯效

struct LightMode: Identifiable, Hashable, Sendable {
    let id: UInt8
    let name: String
    var hasSpeed = true
    var hasColor = true
    /// 方向/样式选项，写在选项字节的高 4 位
    var options: [String] = []

    static let all: [LightMode] = [
        LightMode(id: 0, name: "关闭", hasSpeed: false, hasColor: false),
        LightMode(id: 1, name: "常亮", hasSpeed: false),
        LightMode(id: 2, name: "呼吸"),
        LightMode(id: 3, name: "霓虹", hasColor: false),
        LightMode(id: 4, name: "波浪", options: ["向右", "向左", "向下", "向上"]),
        LightMode(id: 5, name: "涟漪"),
        LightMode(id: 6, name: "雨滴"),
        LightMode(id: 7, name: "蛇形", options: ["Z 字", "往返"]),
        LightMode(id: 8, name: "按键亮起"),
        LightMode(id: 9, name: "汇聚"),
        LightMode(id: 10, name: "正弦波"),
        LightMode(id: 11, name: "万花筒", options: ["向外", "向内"]),
        LightMode(id: 12, name: "线波", options: ["向右", "向左"]),
        LightMode(id: 14, name: "激光"),
        LightMode(id: 15, name: "环形波", options: ["逆时针", "顺时针"]),
        LightMode(id: 16, name: "炫彩"),
        LightMode(id: 17, name: "下雨"),
        LightMode(id: 18, name: "流星"),
        LightMode(id: 19, name: "按键熄灭"),
        LightMode(id: 23, name: "列车"),
        LightMode(id: 24, name: "烟花", options: ["向右", "向左"]),
    ]

    /// 侧灯只支持前 4 种
    static let side: [LightMode] = Array(all.prefix(4))

    static func find(_ id: UInt8) -> LightMode? { all.first { $0.id == id } }
}

struct RGB: Hashable, Sendable, Codable {
    var r: UInt8, g: UInt8, b: UInt8
    static let white = RGB(r: 255, g: 255, b: 255)
    /// 原厂 YC200Common 的预设色（选项字节低 4 位为 0–6 时使用）
    static let presets: [RGB] = [0xFF0000, 0xFF8000, 0xFFFF00, 0x00FF00, 0x00FFFF, 0x0000FF, 0xFF00FF].map(RGB.init(hex:))

    init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
    init(hex: Int) {
        r = UInt8((hex >> 16) & 0xFF); g = UInt8((hex >> 8) & 0xFF); b = UInt8(hex & 0xFF)
    }
}

struct LightSetting: Hashable, Sendable, Codable {
    static let maxSpeed: UInt8 = 4
    static let maxBrightness: UInt8 = 4
    static let colorful: UInt8 = 8   // 炫彩（彩虹）
    static let single: UInt8 = 7     // 单色

    var mode: UInt8 = 1
    var speed: UInt8 = 2          // 0–4，越大越快
    var brightness: UInt8 = 4     // 0–4
    var rainbow = false
    var option: UInt8 = 0
    var color = RGB.white

    func encode(side: Bool) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 8)
        p[0] = side ? Proto.Cmd.setSideLight.rawValue : Proto.Cmd.setLight.rawValue
        p[1] = mode
        if mode != 0 {
            p[2] = Self.maxSpeed - min(speed, Self.maxSpeed)
            p[3] = min(brightness, Self.maxBrightness)
            p[4] = (option & 0x0F) << 4 | (rainbow ? Self.colorful : Self.single)
            // 原厂驱动把纯白改成 FAFFFA 再发
            let c = color == .white ? RGB(hex: 0xFAFFFA) : color
            p[5] = c.r; p[6] = c.g; p[7] = c.b
        } else {
            p[4] = Self.single
        }
        return Proto.packet(p, checksum: .bit8)
    }

    /// resp 为 GET_LEDPARAM / GET_SLEDPARAM 的回应（resp[0] = 命令回显）
    static func decode(_ resp: [UInt8]) -> LightSetting? {
        guard resp.count >= 8 else { return nil }
        var s = LightSetting()
        s.mode = resp[1]
        s.speed = Self.maxSpeed - min(resp[2], Self.maxSpeed)
        s.brightness = min(resp[3], Self.maxBrightness)
        s.option = resp[4] >> 4
        let low = resp[4] & 0x0F
        s.rainbow = low == Self.colorful
        s.color = RGB(r: resp[5], g: resp[6], b: resp[7])
        if low < 7, Int(low) < RGB.presets.count { s.color = RGB.presets[Int(low)] }
        if s.color == RGB(hex: 0xFAFFFA) { s.color = .white }
        return s
    }
}

// MARK: - 键盘选项

struct KBOptions: Hashable, Sendable, Codable {
    var raw2: UInt8 = 0
    var raw3: UInt8 = 0
    var raw4: UInt8 = 0

    private func bit(_ n: UInt8) -> Bool { raw2 & (1 << n) != 0 }
    private mutating func set(_ n: UInt8, _ v: Bool) { if v { raw2 |= 1 << n } else { raw2 &= ~(1 << n) } }

    var winLock: Bool { get { bit(0) } set { set(0, newValue) } }
    /// 原厂读的时候看 bit1|bit2，写的时候只写 bit2
    var macMode: Bool {
        get { raw2 & 0b110 != 0 }
        set { raw2 &= ~0b110; if newValue { raw2 |= 0b100 } }
    }
    var wasdArrowSwap: Bool { get { bit(3) } set { set(3, newValue) } }
    var lightOff: Bool { get { bit(4) } set { set(4, newValue) } }
    var sideLightOff: Bool { get { bit(5) } set { set(5, newValue) } }
    var keyboardLock: Bool { get { bit(7) } set { set(7, newValue) } }
    var powerSave: Bool { get { raw4 != 0 } set { raw4 = newValue ? 1 : 0 } }

    func encode(profile: UInt8) -> [UInt8] {
        Proto.packet([Proto.Cmd.setKBOption.rawValue, profile, raw2, raw3, raw4], checksum: .bit7)
    }

    static func decode(_ resp: [UInt8]) -> KBOptions {
        KBOptions(raw2: resp[2], raw3: resp[3], raw4: resp[4])
    }
}

// MARK: - 休眠

struct SleepTimes: Hashable, Sendable, Codable {
    /// 单位：秒。0 表示不休眠（仅浅睡眠）
    var bluetooth: Int = 120
    var wireless: Int = 120
    var deepBluetooth: Int = 1680
    var deepWireless: Int = 1680

    static func decode(_ r: [UInt8]) -> SleepTimes {
        func u16(_ i: Int) -> Int { Int(r[i + 1]) << 8 | Int(r[i]) }
        return SleepTimes(bluetooth: u16(1), wireless: u16(3), deepBluetooth: u16(5), deepWireless: u16(7))
    }

    func encode() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 16)
        p[0] = Proto.Cmd.setSleep.rawValue
        for (i, v) in [bluetooth, wireless, deepBluetooth, deepWireless].enumerated() {
            p[8 + i * 2] = UInt8(v & 0xFF)
            p[9 + i * 2] = UInt8((v >> 8) & 0xFF)
        }
        return Proto.packet(p, checksum: .bit7)
    }
}

// MARK: 连接模式切换方式（自制固件）

/// 用什么选择有线 / 2.4G / 蓝牙：右上角三模开关、Fn+小键盘 / * -，或两者都用。
enum ModeSource: UInt8, CaseIterable, Identifiable {
    case both = 0
    case switchOnly = 1
    case hotkeyOnly = 2

    var id: UInt8 { rawValue }
    var title: String {
        switch self {
        case .both: "开关和快捷键都用"
        case .switchOnly: "只用三模开关"
        case .hotkeyOnly: "只用快捷键"
        }
    }
}

struct ModeSourceState: Equatable {
    var source: ModeSource
    /// 键盘当前实际所在的连接模式
    var current: UInt8

    /// 原厂固件不认 0x3A，字节 4 会原样留着哨兵值
    static let sentinel: UInt8 = 0xEE

    /// [8..11] 也填哨兵：打了扫键计数补丁的固件会在这里填计数器，原来的固件原样回显
    static func query() -> [UInt8] { Proto.query(.modeSource, [0, 0, 0, sentinel, 0, 0, 0, sentinel, sentinel, sentinel, sentinel]) }

    /// 扫键计数器（固件每真正扫一次键盘矩阵加 1）；固件不支持时返回 nil
    static func scanCount(_ r: [UInt8]) -> UInt32? {
        guard r.count >= 12, r[0] == Proto.Cmd.modeSource.rawValue, r[4] != sentinel,
              Array(r[8..<12]) != [UInt8](repeating: sentinel, count: 4) else { return nil }
        return UInt32(r[8]) | UInt32(r[9]) << 8 | UInt32(r[10]) << 16 | UInt32(r[11]) << 24
    }
    /// 增强固件的版本号（0x3A 应答第 12 字节，见 tools/patch_version.py）。
    /// nil = 原厂固件（不认 0x3A）；0 = 早期增强固件（认 0x3A，但还没有版本号）；1、2… = 带版本号的增强固件
    static func patchVersion(_ r: [UInt8]) -> Int? {
        guard r.count >= 13, r[0] == Proto.Cmd.modeSource.rawValue, r[4] != sentinel else { return nil }
        return Int(r[12])
    }
    static func set(_ s: ModeSource) -> [UInt8] { Proto.query(.modeSource, [1, s.rawValue, 0, sentinel]) }

    /// 不支持时返回 nil
    static func decode(_ r: [UInt8]) -> ModeSourceState? {
        guard r.count >= 5, r[0] == Proto.Cmd.modeSource.rawValue, r[4] != sentinel,
              let src = ModeSource(rawValue: r[2]) else { return nil }
        return ModeSourceState(source: src, current: r[4])
    }

    /// 老版：0 2.4G、1–3 蓝牙、4 有线；SoC 版：0–4 蓝牙通道、5 2.4G、6 有线
    func currentName(soc: Bool) -> String {
        if soc {
            switch current {
            case 0...4: return "蓝牙 \(current + 1)"
            case 5: return "2.4G"
            case 6: return "有线"
            default: return "无线（配对中 / 休眠）"
            }
        }
        switch current {
        case 0: return "2.4G"
        case 1...3: return "蓝牙 \(current)"
        case 4: return "有线"
        default: return "无线（配对中 / 休眠）"
        }
    }
}
