import CryptoKit
import Foundation

/// 驱动内置的改进固件（由 tools/build_firmware.py 从原厂固件生成，放在 Resources/Firmware）。
///
/// 改了固件以后：patch_version.py 的版本号加 1 → 重新跑 build_firmware.py → 把这里的 version / sha256 改成脚本打印的值。
struct ImprovedFirmware: Identifiable, Sendable {
    enum Board: String, Sendable {
        case yc400, yc500
    }

    let board: Board
    let version: Int
    /// 资源文件名（不带扩展名 .bin）
    let resource: String
    let sha256: String
    /// 正常模式的产品 ID
    let appPID: Int
    /// 刷机模式（引导程序）的产品 ID
    let bootPID: Int
    /// 设备号：哪些键盘可以刷这份
    let deviceIDs: Set<Int>
    let title: String
    let notes: [String]

    var id: String { resource }

    static let yc400 = ImprovedFirmware(
        board: .yc400, version: 1, resource: "yc400-634-improved",
        sha256: "728924425a965ef2b6d95d9b21ee049d699193cd369b04649df8b8cd0b8e8e59",
        appPID: 0x4007, bootPID: 0x4001, deviceIDs: [634, 2486],
        title: "旧款主板（yc400）",
        notes: [
            "扫键间隔 2.47 ms → 1.24 ms",
            "三模切换可以用开关、Fn + 小键盘 / * -，或两者都用",
            "Fn 键按下 / 松开会通知驱动（按键测试能测到 Fn）",
            "救砖入口：拔线后按住 Esc 再插线，进刷机模式",
        ])

    static let yc500 = ImprovedFirmware(
        board: .yc500, version: 1, resource: "yc500-909-improved",
        sha256: "ac7be0912ab4fb3844a63a79b7ba863ae53ba3a62d55fd802fa23ff8ae15f299",
        appPID: 0x4015, bootPID: 0x4016, deviceIDs: [909, 2487],
        title: "SoC 主板（yc500）",
        notes: [
            "扫键 2 ms → 1 ms（1000 Hz），有线模式报告真正做到 1000 Hz",
            "修了提速后同一列两个键 1 ms 内先后变化会丢键的问题",
            "扫键计数器：性能页能看到实际扫描率",
            "三模切换可以用开关、Fn + Q/W/E/R，或两者都用（出厂默认只用快捷键）",
            "救砖入口：拔线后按住 Esc 再插线，进刷机模式",
        ])

    static let all = [yc400, yc500]

    static func forDevice(_ id: Int?) -> ImprovedFirmware? {
        guard let id else { return nil }
        return all.first { $0.deviceIDs.contains(id) }
    }

    static func forBootPID(_ pid: Int) -> ImprovedFirmware? { all.first { $0.bootPID == pid } }

    enum LoadError: LocalizedError {
        case missing(String)
        case corrupted(String)
        var errorDescription: String? {
            switch self {
            case let .missing(n): "驱动里找不到固件文件 \(n).bin，请重新编译驱动"
            case let .corrupted(n): "内置固件 \(n).bin 校验不对，可能被改过，已停止"
            }
        }
    }

    /// 读出内置镜像并核对 SHA-256，确保刷进去的就是构建脚本验证过的那一份
    func load() throws -> FirmwareImage {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "bin"),
              let data = try? Data(contentsOf: url) else { throw LoadError.missing(resource) }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard sha == sha256 else { throw LoadError.corrupted(resource) }
        return try FirmwareImage(raw: [UInt8](data))
    }
}
