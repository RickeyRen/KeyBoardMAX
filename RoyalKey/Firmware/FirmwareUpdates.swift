import CryptoKit
import Foundation
import Observation

// 增强固件的分发方式（开源后也站得住）：
// - 不分发任何原厂字节。更新清单（tools/build_firmware.py 生成）里每块主板只有一份“补丁”：我们改过的那些字节；
// - 原厂固件由驱动从厂商服务器下载（和原厂驱动同一个地址），核对 SHA-256，缓存在本机；
// - 本机打上补丁，结果的 SHA-256 必须和清单里的一致才会刷。
// 清单两个来源：编进驱动的那份（离线也能用），和公开仓库里的在线版本（必须有 Ed25519 签名，公钥编在驱动里）。

/// 更新清单（updates/firmware/manifest.json）
struct FirmwareManifest: Codable, Sendable, Equatable {
    var format: Int
    var boards: [String: BoardEntry]

    struct BoardEntry: Codable, Sendable, Equatable {
        var latest: FirmwareRelease
        var changelog: [ChangelogEntry]
    }

    struct ChangelogEntry: Codable, Sendable, Equatable, Identifiable {
        var version: Int
        var date: String
        var notes: [String]
        var id: Int { version }
    }

    static let supportedFormat = 1

    static func decode(_ data: Data) throws -> FirmwareManifest {
        let m = try JSONDecoder().decode(FirmwareManifest.self, from: data)
        guard m.format == supportedFormat else { throw FirmwareUpdateError.unsupportedFormat(m.format) }
        return m
    }

    func entry(_ board: ImprovedFirmware.Board) -> BoardEntry? { boards[board.rawValue] }
}

/// 一个可以刷的增强固件版本：原厂底包 + 补丁
struct FirmwareRelease: Codable, Sendable, Equatable {
    var version: Int
    var date: String
    /// 原厂底包，比如 909_v109
    var base: String
    var baseSHA256: String
    var size: Int
    var resultSHA256: String
    /// 需要的最低驱动 build 号（CFBundleVersion）
    var minDriverBuild: Int
    var chunks: [Chunk]

    struct Chunk: Codable, Sendable, Equatable {
        /// 镜像里的偏移
        var o: Int
        /// 这一段的新内容（base64）
        var d: String
    }

    /// 在原厂镜像上打补丁，生成要刷的镜像。每一步都核对，任何一处不对都拒绝。
    func build(for fw: ImprovedFirmware, stock: FirmwareImage) throws -> FirmwareImage {
        // 补丁必须是给这块主板的原厂底包做的：驱动自己记着每块主板的原厂底包，清单说了不算
        guard base == fw.stockName, baseSHA256 == fw.stockSHA256 else { throw FirmwareUpdateError.wrongBase(base) }
        guard stock.sha256 == fw.stockSHA256 else { throw FirmwareUpdateError.stockMismatch }
        guard size == stock.raw.count else { throw FirmwareUpdateError.badPatch("大小和原厂固件不一样") }
        var raw = stock.raw
        for c in chunks {
            guard let bytes = Data(base64Encoded: c.d), !bytes.isEmpty else { throw FirmwareUpdateError.badPatch("补丁数据坏了") }
            // 引导程序区（升级本来也不写）一个字节都不许碰；也不许越界
            guard c.o >= FirmwareImage.appOffset, c.o + bytes.count <= raw.count else {
                throw FirmwareUpdateError.badPatch(String(format: "偏移 0x%X 超出允许范围", c.o))
            }
            raw.replaceSubrange(c.o..<(c.o + bytes.count), with: bytes)
        }
        let img = try FirmwareImage(raw: raw)
        guard img.sha256 == resultSHA256 else { throw FirmwareUpdateError.resultMismatch }
        return img
    }
}

enum FirmwareUpdateError: LocalizedError, Equatable {
    case unsupportedFormat(Int)
    case badSignature
    case noTrustedKey
    case wrongBase(String)
    case stockMismatch
    case stockDownload(String)
    case badPatch(String)
    case resultMismatch
    case needsNewerDriver(Int)

    var errorDescription: String? {
        switch self {
        case let .unsupportedFormat(f): "更新清单格式 \(f) 这个版本的驱动不认识，请先更新驱动"
        case .badSignature: "在线更新清单的签名不对，已忽略（可能被篡改，或下载不完整）"
        case .noTrustedKey: "这个驱动没有配置固件签名公钥，只用内置的固件，不检查在线更新"
        case let .wrongBase(b): "补丁的原厂底包是 \(b)，和这块主板对不上，已停止"
        case .stockMismatch: "原厂固件校验不对（下载不完整或被改过），已停止"
        case let .stockDownload(s): "下载原厂固件失败：\(s)"
        case let .badPatch(s): "固件补丁不对：\(s)，已停止"
        case .resultMismatch: "打完补丁的固件校验和清单对不上，已停止，没有刷机"
        case let .needsNewerDriver(b): "这个固件版本需要更新的驱动（build \(b) 以上），请先更新驱动"
        }
    }
}

/// 原厂固件：从厂商服务器下载（raw deflate），核对后缓存在 ~/Library/Application Support/RoyalKey/原厂固件/
enum StockFirmware {
    static let server = URL(string: "https://api2.rongyuan.tech:3816/download/fw_upgrade_file/")!

    static var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("RoyalKey/原厂固件", isDirectory: true)
    }

    static func cached(_ fw: ImprovedFirmware) -> FirmwareImage? { cached(name: fw.stockName, sha256: fw.stockSHA256) }

    static func cached(name: String, sha256: String) -> FirmwareImage? {
        let url = cacheDir.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), let img = try? FirmwareImage(fileData: data),
              img.sha256 == sha256 else { return nil }
        return img
    }

    /// 先用缓存，没有再下载。下载的内容核对 SHA-256 后才写进缓存
    static func load(_ fw: ImprovedFirmware) async throws -> FirmwareImage { try await load(name: fw.stockName, sha256: fw.stockSHA256) }

    /// 按厂商服务器上的文件名取原厂固件（raw deflate，或带屏幕型号的 zip），解开后 SHA-256 必须对得上
    static func load(name: String, sha256: String) async throws -> FirmwareImage {
        if let img = cached(name: name, sha256: sha256) { return img }
        var req = URLRequest(url: server.appendingPathComponent(name), timeoutInterval: 60)
        req.setValue("RoyalKey", forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw FirmwareUpdateError.stockDownload("服务器返回 \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            data = d
        } catch let e as FirmwareUpdateError {
            throw e
        } catch {
            throw FirmwareUpdateError.stockDownload(error.localizedDescription)
        }
        guard let img = try? FirmwareImage(fileData: data), img.sha256 == sha256 else { throw FirmwareUpdateError.stockMismatch }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? data.write(to: cacheDir.appendingPathComponent(name), options: .atomic)
        return img
    }

    /// 用户手动选的原厂固件文件（厂商服务器下不了时）：核对通过才收进缓存
    static func importFile(_ url: URL, for fw: ImprovedFirmware) throws {
        let data = try Data(contentsOf: url)
        guard let img = try? FirmwareImage(fileData: data), img.sha256 == fw.stockSHA256 else { throw FirmwareUpdateError.stockMismatch }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try data.write(to: cacheDir.appendingPathComponent(fw.stockName), options: .atomic)
        _ = img
    }
}

/// 检查、缓存增强固件更新
@MainActor @Observable
final class FirmwareUpdates {
    static let shared = FirmwareUpdates()

    /// 在线清单的地址：公开仓库里的 updates/firmware/manifest.json，按顺序试（GitHub 在国内不稳，jsDelivr 做备用）。
    /// 清单带签名，镜像站改不了内容
    nonisolated static let sources: [URL] = [
        URL(string: "https://raw.githubusercontent.com/RickeyRen/KeyBoardMAX/main/updates/firmware/")!,
        URL(string: "https://cdn.jsdelivr.net/gh/RickeyRen/KeyBoardMAX@main/updates/firmware/")!,
    ]

    /// 信任的签名公钥（Ed25519 原始公钥的 base64，tools/sign_manifest.swift pubkey 打印的值）。为空时不接受在线清单
    nonisolated static let trustedKeys: [String] = ["SMURCDyHSEOPXX6qSKTzcitf+9s56uRHvw1GMTc77NA="]

    /// 两次自动检查至少隔多久
    nonisolated static let checkInterval: TimeInterval = 6 * 3600

    private(set) var bundled: FirmwareManifest?
    /// 签名验证通过的在线清单（也缓存在磁盘上，下次启动离线也能用）
    private(set) var online: FirmwareManifest?
    private(set) var lastCheck: Date?
    private(set) var checking = false
    private(set) var lastError: String?

    nonisolated static var driverBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    private static var cacheDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RoyalKey/固件更新", isDirectory: true)
    }

    init(bundle: Bundle = .main) {
        if let url = bundle.url(forResource: "firmware-manifest", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            bundled = try? FirmwareManifest.decode(data)
        }
        lastCheck = UserDefaults.standard.object(forKey: "firmwareUpdateLastCheck") as? Date
        // 上次在线拿到的清单：重新核对签名再用
        let dir = Self.cacheDir
        if let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
           let sig = try? Data(contentsOf: dir.appendingPathComponent("manifest.json.sig")) {
            online = try? Self.verified(data, signature: sig, keys: Self.trustedKeys)
        }
    }

    // MARK: 查询

    /// 这块主板现在能刷的最新版本：内置和在线里版本号大、而且这个驱动能用的那个
    func release(for fw: ImprovedFirmware) -> FirmwareRelease? {
        let candidates = [bundled, online].compactMap { $0?.entry(fw.board)?.latest }
            .filter { $0.minDriverBuild <= Self.driverBuild }
        return candidates.max { $0.version < $1.version }
    }

    /// 在线有更新、但要先更新驱动才能刷的版本
    func blockedRelease(for fw: ImprovedFirmware) -> FirmwareRelease? {
        guard let r = online?.entry(fw.board)?.latest, r.minDriverBuild > Self.driverBuild,
              r.version > (release(for: fw)?.version ?? 0) else { return nil }
        return r
    }

    /// 更新日志（新到旧）：取两份清单里更全的那份
    func changelog(for fw: ImprovedFirmware) -> [FirmwareManifest.ChangelogEntry] {
        let a = bundled?.entry(fw.board)?.changelog ?? [], b = online?.entry(fw.board)?.changelog ?? []
        return (b.first?.version ?? 0) > (a.first?.version ?? 0) ? b : a
    }

    var onlineEnabled: Bool { !Self.trustedKeys.isEmpty }

    // MARK: 检查更新

    /// 距上次检查超过间隔才查（启动时、打开固件页时调用）
    func checkIfDue() async {
        if let last = lastCheck, Date.now.timeIntervalSince(last) < Self.checkInterval { return }
        await check()
    }

    func check() async {
        guard !checking else { return }
        guard onlineEnabled else { lastError = FirmwareUpdateError.noTrustedKey.localizedDescription; return }
        checking = true
        defer { checking = false }
        var errors: [String] = []
        for base in Self.sources {
            do {
                let data = try await Self.fetch(base.appendingPathComponent("manifest.json"))
                let sig = try await Self.fetch(base.appendingPathComponent("manifest.json.sig"))
                let m = try Self.verified(data, signature: sig, keys: Self.trustedKeys)
                online = m
                lastError = nil
                lastCheck = .now
                UserDefaults.standard.set(lastCheck, forKey: "firmwareUpdateLastCheck")
                try? FileManager.default.createDirectory(at: Self.cacheDir, withIntermediateDirectories: true)
                try? data.write(to: Self.cacheDir.appendingPathComponent("manifest.json"), options: .atomic)
                try? sig.write(to: Self.cacheDir.appendingPathComponent("manifest.json.sig"), options: .atomic)
                return
            } catch {
                errors.append("\(base.host ?? "")：\(error.localizedDescription)")
            }
        }
        lastError = "检查更新失败（" + errors.joined(separator: "；") + "）"
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("RoyalKey/\(driverBuild)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"]) }
        return data
    }

    /// 签名对上任一信任的公钥才解析
    nonisolated static func verified(_ data: Data, signature: Data, keys: [String]) throws -> FirmwareManifest {
        guard !keys.isEmpty else { throw FirmwareUpdateError.noTrustedKey }
        let sigText = String(decoding: signature, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sig = Data(base64Encoded: sigText) else { throw FirmwareUpdateError.badSignature }
        let ok = keys.contains { k in
            guard let raw = Data(base64Encoded: k), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
            return pub.isValidSignature(sig, for: data)
        }
        guard ok else { throw FirmwareUpdateError.badSignature }
        return try FirmwareManifest.decode(data)
    }
}
