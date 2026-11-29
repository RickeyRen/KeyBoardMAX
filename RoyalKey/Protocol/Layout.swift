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
    let defaultMatrix: [UInt8]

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
}
