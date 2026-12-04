import Foundation
import UniformTypeIdentifiers
import SwiftUI

/// 键盘配置备份文件（JSON）
struct KeyboardBackup: Codable {
    struct Profile: Codable {
        var index: Int
        var name: String
        var reportRate: Int
        var options: KBOptions
        var matrix: [UInt8]
    }

    var format = "royalkey-backup"
    var version = 1
    var model = "ROYALAXE Y98"
    var deviceID: Int
    var firmware: Int
    var date: Date
    var profiles: [Profile]
    var light: LightSetting
    var sideLight: LightSetting
    var debounce: UInt8
    var sleep: SleepTimes

    static func decode(_ data: Data) throws -> KeyboardBackup {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let b: KeyboardBackup
        do { b = try d.decode(KeyboardBackup.self, from: data) } catch {
            throw BackupError("这不是 KeyBoardMAX 的备份文件，或者文件已经损坏")
        }
        try b.validate()
        return b
    }

    struct BackupError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// 恢复前整体检查一遍：有一项不对就整份拒绝，不写一半（手改过、别的程序生成的、新版驱动写的备份）
    func validate() throws {
        guard format == "royalkey-backup" else { throw BackupError("这不是 KeyBoardMAX 的备份文件") }
        guard version <= Self.currentVersion else { throw BackupError("备份是新版驱动做的（格式版本 \(version)），先把驱动更新到最新版再恢复") }
        guard !profiles.isEmpty else { throw BackupError("备份里没有任何配置档") }
        var seen = Set<Int>()
        for p in profiles {
            guard (0..<Int(KeyboardStore.profileCount)).contains(p.index) else { throw BackupError("备份里有不存在的配置档（序号 \(p.index)）") }
            guard seen.insert(p.index).inserted else { throw BackupError("备份里配置档 \(p.index + 1) 出现了两次") }
            guard Proto.reportRates.contains(where: { $0.hz == p.reportRate }) else {
                throw BackupError("配置档 \(p.index + 1) 的回报率 \(p.reportRate) Hz 不是键盘支持的值")
            }
            guard (504...512).contains(p.matrix.count) else { throw BackupError("配置档 \(p.index + 1) 的键位表不完整（\(p.matrix.count) 字节）") }
        }
        // 灯效编号不按驱动列出的那些卡：备份是从键盘读出来的，固件可能有界面上没列的效果，原样写回就行
        for (l, what) in [(light, "主灯"), (sideLight, "侧灯")] {
            guard l.mode < 32, l.speed <= LightSetting.maxSpeed, l.brightness <= LightSetting.maxBrightness else {
                throw BackupError("备份里的\(what)灯效设置不对")
            }
        }
        guard debounce <= 20 else { throw BackupError("备份里的去抖动 \(debounce) 次扫描不合理") }
        for t in [sleep.bluetooth, sleep.wireless, sleep.deepBluetooth, sleep.deepWireless] where !(0...0xFFFF).contains(t) {
            throw BackupError("备份里的休眠时间 \(t) 秒超出范围")
        }
    }

    static let currentVersion = 1

    func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(self)
    }
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var backup: KeyboardBackup

    init(backup: KeyboardBackup) { self.backup = backup }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        backup = try KeyboardBackup.decode(data)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try backup.encoded())
    }
}
