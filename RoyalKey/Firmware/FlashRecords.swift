import Foundation

/// 防刷错：记住这台电脑上连过哪块主板、刷机刷到哪一步。
///
/// 键盘停在刷机模式时只剩引导程序，读不到设备号，只能看 USB 产品 ID（旧款 0x4001、SoC 0x4016）。
/// 0x4001 是易兆微方案通用的引导程序 ID，别家同方案的键盘也可能是它，所以光凭产品 ID 不够：
/// 1. 刷到一半断了（这里记着“正在刷”）→ 认定就是那块主板；
/// 2. 这台电脑上最近连过、产品 ID 对得上的主板 → 基本可以认定，界面上说明依据；
/// 3. 都没有 → 只按产品 ID 猜，必须用户确认是御斧这把键盘才让刷。
enum FlashRecords {
    struct Record: Codable, Equatable {
        var board: String
        var deviceID: Int?
        var version: Int?
        var date: Date
    }

    enum Identity: Equatable {
        /// 上次在这台电脑上刷到一半
        case interrupted(ImprovedFirmware.Board, Record)
        /// 这台电脑上最近连过的就是这块主板
        case remembered(ImprovedFirmware.Board, Record)
        /// 只有产品 ID 对得上，要用户确认
        case unverified(ImprovedFirmware.Board)

        var board: ImprovedFirmware.Board {
            switch self {
            case let .interrupted(b, _), let .remembered(b, _), let .unverified(b): b
            }
        }

        var needsConfirmation: Bool { if case .unverified = self { true } else { false } }
    }

    private static let pendingKey = "flashPending"
    private static let lastKey = "lastConnectedBoard"

    static func rememberConnected(_ fw: ImprovedFirmware, deviceID: Int) {
        save(Record(board: fw.board.rawValue, deviceID: deviceID, version: nil, date: .now), lastKey)
    }

    static func beginFlash(_ fw: ImprovedFirmware, deviceID: Int?, version: Int) {
        save(Record(board: fw.board.rawValue, deviceID: deviceID, version: version, date: .now), pendingKey)
    }

    static func endFlash() { UserDefaults.standard.removeObject(forKey: pendingKey) }

    // 社区测试的实验性固件（别家键盘）：主板记成 "exp:<设备号>"。
    // 它们的刷机模式产品 ID 和 SoC 版 Y98 一样（0x4016），所以这台电脑最近连的是它们时，Y98 的救砖一律不认，
    // 免得把 Y98 的固件刷进别家键盘；由社区测试页按记录里的型号救砖。
    static func experimentalBoard(_ devID: Int) -> String { "exp:\(devID)" }

    static func rememberConnected(experimental m: ExperimentalModel) {
        save(Record(board: experimentalBoard(m.devID), deviceID: m.devID, version: nil, date: .now), lastKey)
    }

    static func beginFlash(experimental m: ExperimentalModel, stage: ExperimentalModel.Stage) {
        save(Record(board: experimentalBoard(m.devID), deviceID: m.devID,
                    version: ExperimentalModel.Stage.allCases.firstIndex(of: stage), date: .now), pendingKey)
    }

    /// 停在刷机模式的设备是不是社区测试的键盘：刷到一半断了（interrupted）或者这台电脑最近连的就是它
    static func experimentalIdentity(bootPID: Int, pending: Record? = pending, last: Record? = lastConnected,
                                     catalog: ExperimentalCatalog = .bundled) -> (model: ExperimentalModel, interrupted: Bool)? {
        func model(_ r: Record?) -> ExperimentalModel? {
            guard let r, r.board.hasPrefix("exp:"), let m = catalog.model(deviceID: r.deviceID), m.bootPID == bootPID else { return nil }
            return m
        }
        if let m = model(pending) { return (m, true) }
        if pending == nil, let m = model(last) { return (m, false) }
        return nil
    }

    /// 用户说插着的不是记录里那把（比如这台电脑也连过御斧 Y98）：忘掉“最近连过的”，回到按产品 ID + 用户确认
    static func forgetLastConnected() { UserDefaults.standard.removeObject(forKey: lastKey) }

    static var pending: Record? { load(pendingKey) }
    static var lastConnected: Record? { load(lastKey) }

    /// 停在刷机模式的设备（产品 ID）是哪块主板
    static func identify(bootPID: Int, pending: Record? = pending, last: Record? = lastConnected) -> Identity? {
        guard let fw = ImprovedFirmware.forBootPID(bootPID) else { return nil }
        // 刷社区测试固件刷到一半，或者这台电脑最近连的是别家键盘：不当成 Y98
        if let p = pending, p.board.hasPrefix("exp:") { return nil }
        if pending == nil, let l = last, l.board.hasPrefix("exp:") { return nil }
        if let p = pending, p.board == fw.board.rawValue { return .interrupted(fw.board, p) }
        if let l = last, l.board == fw.board.rawValue { return .remembered(fw.board, l) }
        return .unverified(fw.board)
    }

    private static func save(_ r: Record, _ key: String) {
        if let d = try? JSONEncoder().encode(r) { UserDefaults.standard.set(d, forKey: key) }
    }

    private static func load(_ key: String) -> Record? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }
}

extension ImprovedFirmware {
    static func of(_ board: Board) -> ImprovedFirmware { board == .yc400 ? yc400 : yc500 }
}
