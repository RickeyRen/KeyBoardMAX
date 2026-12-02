import Foundation

/// Y98 键盘外观布局和默认键位表，由 tools/extract_layout.py 从原厂驱动生成。
struct KeyboardLayout: Decodable, Sendable {
    struct Key: Decodable, Identifiable, Sendable {
        let name: String
        let hid: UInt8
        let x: Double, y: Double, w: Double, h: Double
        var id: String { "\(name)-\(x)-\(y)" }

        /// 原厂布局里的名字是内部写法（r_Shift、num_1、(space)…），显示时换成键帽上的字
        var displayName: String {
            let fixed: [String: String] = [
                "(space)": "空格", "BackSpace": "Backspace", "Caps Lock": "Caps", "Num Lock": "Num",
                "Page\nUp": "PgUp", "Page\nDown": "PgDn", "Delete": "Del", "Insert": "Ins",
                "num_Enter": "Enter", "num_.": ".", "num_+": "+", "num_-": "-", "num_*": "*", "num_/": "/",
            ]
            if let f = fixed[name] { return f }
            if name.hasPrefix("r_") { return String(name.dropFirst(2)) }
            if name.hasPrefix("num_") { return String(name.dropFirst(4)) }
            return name
        }
    }

    let keys: [Key]
    var defaultMatrix: [UInt8]

    private enum CodingKeys: String, CodingKey { case keys, defaultMatrix }

    var width: Double { keys.map { $0.x + $0.w }.max() ?? 1 }
    var height: Double { keys.map { $0.y + $0.h }.max() ?? 1 }

    /// 键在键位表里的槽位：默认表中 [0,0,hid,0] 的位置。Fn 键不在表里，返回 nil。
    func slot(for key: Key) -> Int? {
        guard key.hid != 0 else { return nil }
        return stride(from: 0, to: defaultMatrix.count, by: 4).first {
            defaultMatrix[$0] == 0 && defaultMatrix[$0 + 2] == key.hid && defaultMatrix[$0 + 1] == 0
        }.map { $0 / 4 }
    }

    func defaultAction(slot: Int) -> KeyAction {
        KeyAction(bytes: Array(defaultMatrix[slot * 4 ..< slot * 4 + 4]))
    }

    static let y98: KeyboardLayout = {
        guard let url = Bundle.main.url(forResource: "y98", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let layout = try? JSONDecoder().decode(KeyboardLayout.self, from: data)
        else { fatalError("缺少 y98.json 资源") }
        return layout
    }()

    /// SoC 版主板（909 / 2487，yc500）的默认键位表。原厂驱动只带了老版（yc400）的表，
    /// SoC 版最下面一排（←、↓、→、小键盘 0、小键盘 .）在键位表里的槽位比老版靠前一格：
    /// 老版 77 空、83 ← 、89 ↓ 、95 → 、101 0、107 . ；SoC 版 77 ← 、83 ↓ 、89 → 、95 0、101 . 、107 空
    /// （2026-12-02 读黄色 Y98 909 出厂的配置档 1、2 得到）。拿老版的表给 SoC 版“恢复默认键位”，
    /// 这几个键会整体错一位：← 没反应、↓ 变 ←、→ 变 ↓、0 变 →、. 变 0。
    static let y98SoC: KeyboardLayout = {
        var l = y98
        let row: [(slot: Int, hid: UInt8)] = [(77, 0x50), (83, 0x51), (89, 0x4F), (95, 0x62), (101, 0x63), (107, 0)]
        for (slot, hid) in row { l.defaultMatrix.replaceSubrange(slot * 4 ..< slot * 4 + 4, with: [0, 0, hid, 0]) }
        return l
    }()

    /// 把一份键位表从一种主板的槽位排法换到另一种（备份恢复到另一种主板时用）：每个键按名字找两边的槽位搬过去，
    /// 两边槽位一样的原样保留
    func convert(_ matrix: [UInt8], to target: KeyboardLayout) -> [UInt8] {
        var out = matrix
        for k in keys {
            guard let from = slot(for: k), let to = target.slot(for: k), from != to,
                  matrix.count >= from * 4 + 4, out.count >= to * 4 + 4 else { continue }
            out.replaceSubrange(to * 4 ..< to * 4 + 4, with: matrix[from * 4 ..< from * 4 + 4])
        }
        // 目标表里没有键的槽位（比如 SoC 的 107）清空
        for i in stride(from: 0, to: min(out.count, target.defaultMatrix.count), by: 4)
        where target.defaultMatrix[i ..< i + 4].allSatisfy({ $0 == 0 }) && defaultMatrix[i ..< i + 4].contains(where: { $0 != 0 }) {
            out.replaceSubrange(i ..< i + 4, with: [0, 0, 0, 0])
        }
        return out
    }
}
