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
        let b = try d.decode(KeyboardBackup.self, from: data)
        guard b.format == "royalkey-backup" else { throw CocoaError(.fileReadCorruptFile) }
        return b
    }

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
