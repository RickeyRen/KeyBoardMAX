import Foundation

/// 社区测试用的“实验性固件”：移植到别家同芯片键盘的增强固件（tools/build_experimental.py 生成目录）。
///
/// 这些型号我们没有实物，只在仿真里验证过，所以分三个阶段一步步放开：
/// 1. 核对 + 刷回原厂：设备号、原厂版本对得上；再刷一次原厂固件，证明这把键盘的刷机通路是好的；
/// 2. 救砖入口：刷只加了“按住 Esc 插线进刷机”的版本，用户实际按一次，进得去就自动刷回原厂；
/// 3. 完整增强固件：刷完读回版本号和扫键计数，算出实际扫描率。
/// 每一步的结果记在本机，最后生成一份测试报告给维护者。
struct ExperimentalCatalog: Codable, Sendable {
    var format: Int
    var models: [ExperimentalModel]

    static let supportedFormat = 1

    static let bundled: ExperimentalCatalog = {
        guard let url = Bundle.main.url(forResource: "experimental-firmware", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let c = try? JSONDecoder().decode(ExperimentalCatalog.self, from: data),
              c.format == supportedFormat else { return ExperimentalCatalog(format: supportedFormat, models: []) }
        return c
    }()

    func model(deviceID: Int?) -> ExperimentalModel? {
        guard let deviceID else { return nil }
        return models.first { $0.devID == deviceID }
    }
}

struct ExperimentalModel: Codable, Sendable, Identifiable, Equatable {
    var devID: Int
    var name: String
    /// 原厂固件（厂商服务器上的文件名）和解开后的 SHA-256
    var stock: String
    var stockSHA256: String
    /// 原厂固件版本（GET_REV 读到的值，例如 1.08 → 0x108）
    var stockVersion: Int
    var appPID: Int
    var bootPID: Int
    var status: Status
    /// 维护者收到的、完整测过的报告数
    var testers: Int
    var size: Int
    var rescue: Patch
    var full: Patch

    var id: Int { devID }

    enum Status: String, Codable, Sendable {
        /// 没人在真机上测过
        case unverified
        /// 救砖入口在真机上验证过（之后刷坏了也救得回来）
        case rescue
        /// 完整增强固件在真机上验证过
        case verified

        var title: String {
            switch self {
            case .unverified: "未验证"
            case .rescue: "救砖入口已验证"
            case .verified: "完整验证"
            }
        }
    }

    struct Patch: Codable, Sendable, Equatable {
        var version: Int?
        var resultSHA256: String
        var chunks: [FirmwareRelease.Chunk]
    }

    enum Stage: String, Codable, Sendable, CaseIterable {
        case stock, rescue, full

        var title: String {
            switch self {
            case .stock: "原厂固件"
            case .rescue: "救砖入口测试版"
            case .full: "增强固件"
            }
        }
    }

    var stockVersionText: String { String(format: "%X.%02X", stockVersion >> 8, stockVersion & 0xFF) }

    /// 要刷的镜像：原厂（核对 SHA-256）或原厂 + 补丁（每一步都核对，任何一处不对都拒绝）
    func image(_ stage: Stage, stock img: FirmwareImage) throws -> FirmwareImage {
        guard img.sha256 == stockSHA256 else { throw FirmwareUpdateError.stockMismatch }
        guard img.raw.count == size else { throw FirmwareUpdateError.badPatch("大小和原厂固件不一样") }
        let patch: Patch
        switch stage {
        case .stock: return img
        case .rescue: patch = rescue
        case .full: patch = full
        }
        var raw = img.raw
        for c in patch.chunks {
            guard let bytes = Data(base64Encoded: c.d), !bytes.isEmpty else { throw FirmwareUpdateError.badPatch("补丁数据坏了") }
            guard c.o >= FirmwareImage.appOffset, c.o + bytes.count <= raw.count else {
                throw FirmwareUpdateError.badPatch(String(format: "偏移 0x%X 超出允许范围", c.o))
            }
            raw.replaceSubrange(c.o..<(c.o + bytes.count), with: bytes)
        }
        let out = try FirmwareImage(raw: raw)
        guard out.sha256 == patch.resultSHA256 else { throw FirmwareUpdateError.resultMismatch }
        return out
    }
}

/// 一把键盘的社区测试进度（按设备号记在本机）
struct CommunityTestRecord: Codable, Equatable, Sendable {
    var devID: Int
    /// 第 1 阶段：设备号、原厂版本核对通过的时间
    var checked: Date?
    /// 第 1 阶段：刷回原厂固件成功（刷机通路是好的）
    var stockFlashed: Date?
    /// 第 2 阶段：刷了救砖入口测试版
    var rescueFlashed: Date?
    /// 第 2 阶段：按住 Esc 插线确实进了刷机模式
    var rescueEntered: Date?
    /// 第 3 阶段：完整增强固件刷入并读到版本号
    var fullFlashed: Date?
    /// 第 3 阶段：实测扫描率（扫键计数器两次读数之差 / 时间）
    var scanHz: Double?
    /// 出过的问题（时间 + 阶段 + 说明）
    var problems: [String] = []

    /// 现在可以做第几阶段（1–3），全做完是 4
    var nextStage: Int {
        if stockFlashed == nil { return 1 }
        if rescueEntered == nil { return 2 }
        if fullFlashed == nil || scanHz == nil { return 3 }
        return 4
    }
}

enum CommunityTests {
    private static let key = "communityTests"

    static func record(_ devID: Int) -> CommunityTestRecord {
        all()[String(devID)] ?? CommunityTestRecord(devID: devID)
    }

    static func update(_ devID: Int, _ change: (inout CommunityTestRecord) -> Void) {
        var d = all()
        var r = d[String(devID)] ?? CommunityTestRecord(devID: devID)
        change(&r)
        d[String(devID)] = r
        if let data = try? JSONEncoder().encode(d) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func reset(_ devID: Int) {
        var d = all()
        d[String(devID)] = nil
        if let data = try? JSONEncoder().encode(d) { UserDefaults.standard.set(data, forKey: key) }
    }

    private static func all() -> [String: CommunityTestRecord] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: CommunityTestRecord].self, from: $0) } ?? [:]
    }

    static let repository = URL(string: "https://github.com/RickeyRen/KeyBoardMAX")!

    /// 在公开仓库里新建一个填好报告的 issue（用户在浏览器里看过再提交）
    static func issueURL(_ report: String) -> URL? {
        let title = report.split(separator: "\n").first.map { $0.replacingOccurrences(of: "## ", with: "") } ?? "社区测试报告"
        var c = URLComponents(url: repository.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "labels", value: "community-test"),
                         URLQueryItem(name: "body", value: report)]
        return c?.url
    }

    /// 给维护者的测试报告（Markdown）。只有键盘型号、固件和测试结果，不带任何个人信息
    static func report(_ m: ExperimentalModel, _ r: CommunityTestRecord, driver: String, os: String) -> String {
        let f = ISO8601DateFormatter()
        func when(_ d: Date?) -> String { d.map { "通过（\(f.string(from: $0))）" } ?? "未做" }
        var lines = [
            "## 社区测试报告：\(m.name)",
            "",
            "| 项目 | 结果 |",
            "|---|---|",
            "| 设备号 | \(m.devID) |",
            "| 原厂固件 | \(m.stock)（\(m.stockVersionText)） |",
            "| 增强固件版本 | \(m.full.version.map(String.init) ?? "—") |",
            "| 驱动 | \(driver) |",
            "| 系统 | \(os) |",
            "| 1. 设备号和原厂版本核对 | \(when(r.checked)) |",
            "| 1. 刷回原厂固件 | \(when(r.stockFlashed)) |",
            "| 2. 刷救砖入口测试版 | \(when(r.rescueFlashed)) |",
            "| 2. 按住 Esc 插线进刷机模式 | \(when(r.rescueEntered)) |",
            "| 3. 刷完整增强固件 | \(when(r.fullFlashed)) |",
            "| 3. 实测扫描率 | \(r.scanHz.map { String(format: "%.0f Hz", $0) } ?? "未测") |",
        ]
        lines += ["", "### 出过的问题", ""]
        lines += r.problems.isEmpty ? ["没有"] : r.problems.map { "- \($0)" }
        lines += ["", "### 手动检查（请自己填）", "",
                  "- [ ] 所有键都能用（驱动“按键测试”页或任意文本框逐个按）",
                  "- [ ] 灯光正常，没有闪烁",
                  "- [ ] 三模切换（有线 / 2.4G / 蓝牙）和原来一样",
                  "- [ ] Fn 组合键正常",
                  "- [ ] 用了一段时间没有掉线、卡键",
                  "", "补充说明："]
        return lines.joined(separator: "\n")
    }
}
