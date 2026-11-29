import Foundation

/// 键位表里每个键占 4 字节，编码规则来自原厂 Dk2017.configsToMatrix / getKeyConfig。
enum KeyAction: Hashable, Sendable {
    case disabled
    /// [0, 修饰键HID, 键码, 第二键码]
    case key(modifier: UInt8, code: UInt8, code2: UInt8)
    /// [1, 0, 240..., x]
    case mouse([UInt8])
    /// [3, 0, 低8位, 高8位]，Consumer Page 用法码
    case media(UInt16)
    /// [9, 宏类型, 宏编号, 0]
    case macro(type: UInt8, index: UInt8)
    /// [10, ...] Fn 之类的键盘内部功能
    case function([UInt8])
    case raw([UInt8])

    init(bytes b: [UInt8]) {
        precondition(b.count == 4)
        switch b[0] {
        case 0 where b == [0, 0, 0, 0]: self = .disabled
        case 0: self = .key(modifier: b[1], code: b[2], code2: b[3])
        case 1: self = .mouse(b)
        case 3: self = .media(UInt16(b[3]) << 8 | UInt16(b[2]))
        case 9: self = .macro(type: b[1], index: b[2])
        case 10: self = .function(b)
        default: self = .raw(b)
        }
    }

    var bytes: [UInt8] {
        switch self {
        case .disabled: [0, 0, 0, 0]
        case let .key(m, c, c2): [0, m, c, c2]
        case let .mouse(b), let .function(b), let .raw(b): b
        case let .media(u): [3, 0, UInt8(u & 0xFF), UInt8(u >> 8)]
        case let .macro(t, i): [9, t, i, 0]
        }
    }

    static func plain(_ code: UInt8) -> KeyAction { .key(modifier: 0, code: code, code2: 0) }

    var label: String {
        switch self {
        case .disabled: return "禁用"
        case let .key(m, c, c2):
            var parts: [String] = []
            if m != 0 { parts.append(HIDKeys.name(m)) }
            parts.append(HIDKeys.name(c))
            if c2 != 0 { parts.append(HIDKeys.name(c2)) }
            return parts.joined(separator: "+")
        case let .mouse(b):
            return SpecialKeys.mouse.first { $0.bytes == b }?.name ?? "鼠标"
        case let .media(u):
            return SpecialKeys.media.first { $0.bytes == KeyAction.media(u).bytes }?.name ?? String(format: "媒体 %03X", u)
        case let .macro(_, i): return "宏 \(i + 1)"
        case .function: return "Fn 功能"
        case let .raw(b): return b.map { String(format: "%02X", $0) }.joined(separator: " ")
        }
    }
}

struct SpecialKey: Identifiable, Hashable, Sendable {
    let name: String
    let bytes: [UInt8]
    var id: String { name }
    var action: KeyAction { KeyAction(bytes: bytes) }
}

/// 来自原厂 res/映射 模块的 specialFunTablectionMap 与鼠标键表
enum SpecialKeys {
    static let media: [SpecialKey] = [
        .init(name: "播放/暂停", bytes: [3, 0, 205, 0]),
        .init(name: "上一曲", bytes: [3, 0, 182, 0]),
        .init(name: "下一曲", bytes: [3, 0, 181, 0]),
        .init(name: "停止", bytes: [3, 0, 183, 0]),
        .init(name: "静音", bytes: [3, 0, 226, 0]),
        .init(name: "音量减", bytes: [3, 0, 234, 0]),
        .init(name: "音量加", bytes: [3, 0, 233, 0]),
        .init(name: "屏幕亮度减", bytes: [3, 0, 112, 0]),
        .init(name: "屏幕亮度加", bytes: [3, 0, 111, 0]),
        .init(name: "计算器", bytes: [3, 0, 146, 1]),
        .init(name: "邮件", bytes: [3, 0, 138, 1]),
        .init(name: "我的电脑", bytes: [3, 0, 148, 1]),
        .init(name: "播放器", bytes: [3, 0, 131, 1]),
        .init(name: "搜索", bytes: [3, 0, 33, 2]),
        .init(name: "主页", bytes: [3, 0, 35, 2]),
        .init(name: "返回", bytes: [3, 0, 36, 2]),
        .init(name: "刷新", bytes: [3, 0, 39, 2]),
    ]

    static let shortcuts: [SpecialKey] = [
        .init(name: "Win+L 锁屏", bytes: [0, 0, 227, 15]),
        .init(name: "Win+- 缩小", bytes: [0, 0, 227, 45]),
        .init(name: "Win+= 放大", bytes: [0, 0, 227, 46]),
        .init(name: "Ctrl+空格 切换输入法", bytes: [0, 224, 44, 0]),
        .init(name: "左括号 (", bytes: [0, 0, 229, 38]),
        .init(name: "右括号 )", bytes: [0, 0, 229, 39]),
        .init(name: "左花括号 {", bytes: [0, 225, 47, 0]),
        .init(name: "右花括号 }", bytes: [0, 225, 48, 0]),
    ]

    static let mouse: [SpecialKey] = [
        .init(name: "鼠标左键", bytes: [1, 0, 240, 0]),
        .init(name: "鼠标右键", bytes: [1, 0, 241, 0]),
        .init(name: "鼠标中键", bytes: [1, 0, 242, 0]),
        .init(name: "鼠标前进", bytes: [1, 0, 243, 0]),
        .init(name: "鼠标后退", bytes: [1, 0, 244, 0]),
        .init(name: "滚轮向上", bytes: [1, 0, 245, 1]),
        .init(name: "滚轮向下", bytes: [1, 0, 245, 255]),
    ]
}

/// HID 键盘页（0x07）用法码名称
enum HIDKeys {
    static let modifiers: [(name: String, code: UInt8)] = [
        ("无", 0), ("Ctrl", 0xE0), ("Shift", 0xE1), ("Alt/Option", 0xE2), ("Win/Cmd", 0xE3),
    ]

    static let groups: [(title: String, codes: [UInt8])] = [
        ("字母", Array(0x04...0x1D)),
        ("数字和符号", Array(0x1E...0x27) + [0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x64]),
        ("功能键", Array(0x3A...0x45) + Array(0x68...0x73)),
        ("编辑和导航", [0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x39, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F, 0x50, 0x51, 0x52, 0x65]),
        ("修饰键", Array(0xE0...0xE7)),
        ("小键盘", Array(0x53...0x63)),
    ]

    private static let names: [UInt8: String] = {
        var d: [UInt8: String] = [:]
        for (i, c) in (0x04...0x1D).enumerated() { d[UInt8(c)] = String(UnicodeScalar(UInt8(65 + i))) }
        for (i, c) in (0x1E...0x26).enumerated() { d[UInt8(c)] = "\(i + 1)" }
        d[0x27] = "0"
        for (i, c) in (0x3A...0x45).enumerated() { d[UInt8(c)] = "F\(i + 1)" }
        for (i, c) in (0x68...0x73).enumerated() { d[UInt8(c)] = "F\(i + 13)" }
        let extra: [UInt8: String] = [
            0x28: "Enter", 0x29: "Esc", 0x2A: "Backspace", 0x2B: "Tab", 0x2C: "空格",
            0x2D: "-", 0x2E: "=", 0x2F: "[", 0x30: "]", 0x31: "\\", 0x32: "#", 0x33: ";", 0x34: "'",
            0x35: "`", 0x36: ",", 0x37: ".", 0x38: "/", 0x39: "Caps",
            0x46: "PrtSc", 0x47: "ScrLk", 0x48: "Pause", 0x49: "Insert", 0x4A: "Home", 0x4B: "PgUp",
            0x4C: "Delete", 0x4D: "End", 0x4E: "PgDn", 0x4F: "→", 0x50: "←", 0x51: "↓", 0x52: "↑",
            0x53: "NumLk", 0x54: "小键盘 /", 0x55: "小键盘 *", 0x56: "小键盘 -", 0x57: "小键盘 +",
            0x58: "小键盘 Enter", 0x59: "小键盘 1", 0x5A: "小键盘 2", 0x5B: "小键盘 3", 0x5C: "小键盘 4",
            0x5D: "小键盘 5", 0x5E: "小键盘 6", 0x5F: "小键盘 7", 0x60: "小键盘 8", 0x61: "小键盘 9",
            0x62: "小键盘 0", 0x63: "小键盘 .", 0x64: "ISO \\", 0x65: "菜单",
            0xE0: "左 Ctrl", 0xE1: "左 Shift", 0xE2: "左 Alt", 0xE3: "左 Win",
            0xE4: "右 Ctrl", 0xE5: "右 Shift", 0xE6: "右 Alt", 0xE7: "右 Win",
        ]
        d.merge(extra) { $1 }
        return d
    }()

    static func name(_ code: UInt8) -> String { names[code] ?? String(format: "0x%02X", code) }
}
