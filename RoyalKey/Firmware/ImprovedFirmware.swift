import CryptoKit
import Foundation

/// 驱动内置的增强固件（由 tools/build_firmware.py 从原厂固件生成，放在 Resources/Firmware）。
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
    /// 基于哪个原厂版本（显示用，和 0x80 读到的固件版本一致）
    let baseVersion: String
    /// 原厂和改进后的时序（毫秒）
    let stock: Timing
    let improved: Timing
    /// 时序是真机实测（性能页）还是按固件代码推算
    let measured: Bool
    let features: [Feature]

    struct Timing: Sendable {
        /// 多久扫一遍键盘
        let scanMs: Double
        /// 多久处理一次按键、生成一份报告（有线）
        let reportMs: Double

        var scanHz: Double { 1000 / scanMs }
        var reportHz: Double { min(1000, 1000 / reportMs) }      // USB 全速轮询上限 1000 Hz

        /// 平均按键延迟：等到下一次扫描（半个周期）+ 去抖（N 次扫描）+ 等报告生成（报告比扫描慢时平均多等的部分）+ USB 轮询（半个 1 ms）
        func latency(debounce: Int) -> (scan: Double, debounce: Double, report: Double, usb: Double) {
            (scanMs / 2, Double(debounce) * scanMs, max(0, reportMs - scanMs) / 2, 0.5)
        }
    }

    struct Feature: Sendable, Identifiable {
        let icon: String
        let title: String
        let detail: String
        var id: String { title }
    }

    var id: String { resource }

    static let name = "增强固件"
    /// 对外显示的版本号：原厂版本.修订号，比如 1.09.1
    var versionString: String { "\(baseVersion).\(version)" }

    static let yc400 = ImprovedFirmware(
        board: .yc400, version: 13, resource: "yc400-634-improved",
        sha256: "29026ec07080f30ad686a05da70e937318bb073bfbf41bb8aa88d45388b9f705",
        appPID: 0x4007, bootPID: 0x4001, deviceIDs: [634, 2486],
        title: "旧款主板（yc400）", baseVersion: "4.10",
        // 实测（扫键计数器，白色 D98）：原厂定时 122.6 Hz（一轮 8.16 ms）。19 格里每格都要用 GPIO 逐位给灯驱芯片送数据，
        // 中断常常超过定时周期，缩短周期最多约 195 Hz。增强固件用定时器 3 定节拍、在灯光中断全黑的空档扫键（patch_scan1k.py），
        // 实测扫描率 1184 Hz（4.10.10）、有线报告最短间隔 0.98 ms（性能页）。
        stock: Timing(scanMs: 8.16, reportMs: 8.16), improved: Timing(scanMs: 0.845, reportMs: 0.845), measured: true,
        features: [
            Feature(icon: "switch.2", title: "三模切换方式", detail: "开关、Fn + 小键盘 / * -，或两者都用；快捷键切到蓝牙后 Fn+Q/W/E 也能选通道、长按配对"),
            Feature(icon: "fn", title: "Fn 键通知", detail: "按下、松开都告诉驱动，按键测试能测到 Fn"),
            Feature(icon: "checkmark.shield", title: "扫键不等灯光", detail: "在每列灯切换的全黑瞬间扫键，每秒 1000 次以上，灯光一点不闪"),
            Feature(icon: "waveform.path.ecg", title: "扫键计数器", detail: "实时显示键盘真实的扫描率，2.4G 下也能看"),
            Feature(icon: "antenna.radiowaves.left.and.right", title: "2.4G 下改键", detail: "键位表分段收发，经接收器也能改键、认出是哪一把"),
            Feature(icon: "cross.case", title: "救砖入口", detail: "拔线后按住 Esc 再插上，进刷机模式重刷"),
            Feature(icon: "number", title: "固件版本号", detail: "驱动认得出增强固件和版本，刷完自动核对"),
        ])

    static let yc500 = ImprovedFirmware(
        board: .yc500, version: 2, resource: "yc500-909-improved",
        sha256: "a60ff8883eb1f8e6a816ebd42cb85fe6bee87943a92a221a7975a28803d3c65c",
        appPID: 0x4015, bootPID: 0x4016, deviceIDs: [909, 2487],
        title: "SoC 主板（yc500）", baseVersion: "1.09",
        // 实测（性能页）：原厂扫描 ~500 Hz、报告最短 2 ms；改进后扫描 1005 Hz、报告最短 0.98 ms
        stock: Timing(scanMs: 2.0, reportMs: 2.0), improved: Timing(scanMs: 1.0, reportMs: 1.0), measured: true,
        features: [
            Feature(icon: "checkmark.shield", title: "提速不丢键", detail: "扫得更快，同一列两个键 1 ms 内先后按也都认得到"),
            Feature(icon: "waveform.path.ecg", title: "扫键计数器", detail: "性能页实时显示键盘真实的扫描率"),
            Feature(icon: "switch.2", title: "三模切换方式", detail: "开关、Fn + Q/W/E/R，或两者都用"),
            Feature(icon: "fn", title: "Fn 键通知", detail: "按下、松开都告诉驱动，按键测试能测到 Fn"),
            Feature(icon: "cross.case", title: "救砖入口", detail: "拔线后按住 Esc 再插上，进刷机模式重刷"),
            Feature(icon: "number", title: "固件版本号", detail: "驱动认得出增强固件和版本，刷完自动核对"),
        ])

    /// 这份固件有没有提速（旧款主板没有：扫键速度被灯光刷新卡住）
    var speedsUp: Bool { improved.scanMs < stock.scanMs - 0.01 }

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
