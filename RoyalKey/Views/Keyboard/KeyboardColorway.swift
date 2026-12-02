import AppKit

/// 键盘配色。颜色按官方产品图取色，模型本身是程序生成的，不使用任何官方图片。
enum KeyboardColorway: String, CaseIterable, Identifiable, Sendable {
    case y98Pink, y98Yellow, d98White, d98Black

    var id: String { rawValue }

    /// D98（铝框、透光键帽）和 Y98（磨砂外壳）的外壳细节不同
    var isD98: Bool { self == .d98White || self == .d98Black }

    /// 只有 D98 有左右侧灯；Y98 没有（2026-12-02 用户确认粉色 Y98 没有侧灯），不显示侧灯设置、模型上也不画
    var hasSideLight: Bool { isD98 }

    var title: String {
        switch self {
        case .y98Pink: "Y98 粉色（糖果工厂）"
        case .y98Yellow: "Y98 黄色（蒸汽朋克）"
        case .d98White: "D98 白色"
        case .d98Black: "D98 黑色"
        }
    }

    /// 侧边栏显示的名字
    var shortName: String {
        switch self {
        case .y98Pink: "Y98 粉色"
        case .y98Yellow: "Y98 黄色"
        case .d98White: "D98 白色"
        case .d98Black: "D98 黑色"
        }
    }

    struct Palette {
        var caseTop: NSColor
        /// 外壳底部那一圈
        var caseBase: NSColor
        var plate: NSColor
        var alphaCap: NSColor
        var accentCap: NSColor
        var alphaLegend: NSColor
        var accentLegend: NSColor
        /// D98 是侧刻透光键帽：字符在键帽正面，会被背光点亮
        var sideLegends: Bool
    }

    var palette: Palette {
        func c(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        switch self {
        case .y98Pink:
            return Palette(caseTop: c(0xEDC3CB), caseBase: c(0xE5345C), plate: c(0xF4ECEE),
                           alphaCap: c(0xF7DCE0), accentCap: c(0xE8375E),
                           alphaLegend: c(0xD9466A), accentLegend: c(0xFFF4F6), sideLegends: false)
        case .y98Yellow:
            // 蒸汽朋克：灰色上盖、黄色下壳，深灰字母键配黄色功能键（对照评测实拍）
            return Palette(caseTop: c(0x8C8F94), caseBase: c(0xF2AE1C), plate: c(0xA9ACB0),
                           alphaCap: c(0x45474D), accentCap: c(0xF5B223),
                           alphaLegend: c(0xE6E6E6), accentLegend: c(0x4E4A42), sideLegends: false)
        case .d98White:
            return Palette(caseTop: c(0xD9DADD), caseBase: c(0xC9CACD), plate: c(0xE8E8E8),
                           alphaCap: c(0xEDEDEB), accentCap: c(0xEDEDEB),
                           alphaLegend: c(0xB4B4B4), accentLegend: c(0xB4B4B4), sideLegends: true)
        case .d98Black:
            return Palette(caseTop: c(0x1C1C1E), caseBase: c(0x121213), plate: c(0x0E0E0F),
                           alphaCap: c(0x232326), accentCap: c(0x232326),
                           alphaLegend: c(0xF2F2F2), accentLegend: c(0xF2F2F2), sideLegends: true)
        }
    }

    /// 撞色键：Esc、F5–F8、修饰键、回车、退格、方向键、编辑键、小键盘运算符（对照 Y98 产品图）
    static func isAccent(_ key: KeyboardLayout.Key) -> Bool {
        if key.name == "FN" { return true }
        let hids: Set<UInt8> = [41, 62, 63, 64, 65, 43, 57, 40, 42, 73, 75, 76, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88,
                                0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7]
        return hids.contains(key.hid)
    }
}
