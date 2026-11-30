import Foundation
import IOKit.hid
import Observation

@MainActor
@Observable
final class KeyboardStore {
    enum Status: Equatable {
        case searching
        case loading
        case ready
        case failed(String)
    }

    private(set) var status: Status = .searching
    private(set) var firmware: UInt16?
    private(set) var deviceID: Int?
    /// USB 序列号，用来区分几把同型号的键盘（各自记住配色）
    private(set) var serial: String?

    var profile: UInt8 = 0
    var reportRate = 1000
    var options = KBOptions()
    var light = LightSetting()
    var sideLight = LightSetting()
    var debounce: UInt8 = 5
    var sleep = SleepTimes()
    /// 模式切换方式；nil = 固件不支持（原厂固件）
    var modeSource: ModeSourceState?
    /// 当前配置档的键位表（512 字节）
    var matrix: [UInt8] = []

    private(set) var busy = false
    var lastError: String?
    var toast: String?

    let layout = KeyboardLayout.y98
    static let profileCount: UInt8 = 3
    /// 634 = Y98 老版（yc400）；909 = Y98 SoC 版、2487 = D98 SoC 版（yc500，同一块板子）
    static let knownDeviceIDs: Set<Int> = [634, 909, 2487]
    /// SoC 版的连接模式编号不同（0–4 蓝牙、5 2.4G、6 有线）
    var isSoC: Bool { deviceID == 909 || deviceID == 2487 }

    @ObservationIgnored private let monitor = HIDMonitor()
    @ObservationIgnored private var device: KeyboardDevice?

    /// 单元测试以本 App 为宿主运行，测试结束进程会被直接杀掉。
    /// 那时候如果正在和键盘通信，可能让键盘卡住甚至掉线，所以测试时完全不碰硬件。
    static var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init() {
        guard !Self.isRunningTests else { return }
        monitor.onAttach = { [weak self] in self?.attach($0) }
        monitor.onRemove = { [weak self] in self?.remove($0) }
        monitor.start()
    }

    // MARK: 连接

    private func attach(_ dev: IOHIDDevice) {
        guard device == nil else { return }
        let kd = KeyboardDevice(device: dev)
        let r = kd.open()
        guard r == kIOReturnSuccess else {
            status = .failed(String(format: "无法打开键盘（0x%08X）。如果是权限问题，请在“系统设置 → 隐私与安全性 → 输入监控”里允许本应用。", r))
            return
        }
        device = kd
        serial = IOHIDDeviceGetProperty(dev, kIOHIDSerialNumberKey as CFString) as? String
        Task { await reloadAll() }
    }

    private func remove(_ dev: IOHIDDevice) {
        guard let d = device, d.device == dev else { return }
        d.close()
        device = nil
        status = .searching
        firmware = nil
        deviceID = nil
    }

    // MARK: 后台执行

    /// 在后台线程跑阻塞 IO，结果回到主线程。
    private func io<T: Sendable>(_ body: @escaping @Sendable (KeyboardDevice) throws -> T) async throws -> T {
        guard let d = device else { throw HIDError.disconnected }
        return try await Task.detached(priority: .userInitiated) { try body(d) }.value
    }

    /// 执行一个写入操作：忙碌状态、成功提示、错误提示都在这里统一处理。
    @discardableResult
    private func run(_ what: String, success: String? = "已保存到键盘", _ body: () async throws -> Void) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await body()
            lastError = nil
            if let success { showToast(success) }
            return true
        } catch {
            lastError = "\(what)失败：\(error.localizedDescription)"
            return false
        }
    }

    @ObservationIgnored private var toastTask: Task<Void, Never>?

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled { toast = nil }
        }
    }

    func reloadAll() async {
        status = .loading
        do {
            let rev = try await io { try $0.query(Proto.query(.getRev)) }
            firmware = UInt16(rev[2]) << 8 | UInt16(rev[1])
            let info = try await io { try $0.query(Proto.query(.getInfo)) }
            deviceID = Int(info[2]) << 8 | Int(info[1])
            let prof = try await io { try $0.query(Proto.query(.getProfile)) }
            profile = min(prof[1], Self.profileCount - 1)
            try await loadProfileData()
            let deb = try await io { try $0.query(Proto.query(.getDebounce)) }
            debounce = deb[2]
            let sl = try await io { try $0.query(Proto.query(.getSleep)) }
            sleep = SleepTimes.decode(sl)
            modeSource = await probeModeSource()
            status = .ready
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// 和配置档相关的设置：回报率、选项、灯效、键位
    private func loadProfileData() async throws {
        let p = profile
        let rr = try await io { try $0.query(Proto.query(.getReportRate, [p])) }
        reportRate = Proto.reportRates.first { $0.code == rr[2] }?.hz ?? 1000
        let op = try await io { try $0.query(Proto.query(.getKBOption, [p])) }
        options = KBOptions.decode(op)
        let l = try await io { try $0.query(Proto.query(.getLight)) }
        light = LightSetting.decode(l) ?? light
        let s = try await io { try $0.query(Proto.query(.getSideLight)) }
        sideLight = LightSetting.decode(s) ?? sideLight
        matrix = try await io { try $0.readMatrix(profile: p) }
    }

    // MARK: 写入

    func switchProfile(_ p: UInt8) async {
        guard p != profile else { return }
        await run("切换配置档", success: "已切换到\(profileName(p))") {
            let pkt = Proto.packet([Proto.Cmd.setProfile.rawValue, p], checksum: .bit7)
            try await io { try $0.write(pkt, postDelay: 300) }
            profile = p
            try await loadProfileData()
        }
    }

    func applyReportRate(_ hz: Int) async {
        guard let code = Proto.reportRates.first(where: { $0.hz == hz })?.code else { return }
        let p = profile
        await run("设置回报率") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.setReportRate.rawValue, p, code], checksum: .bit7), postDelay: 500) }
            reportRate = hz
        }
    }

    func applyOptions(_ o: KBOptions) async {
        let p = profile
        await run("设置键盘选项") {
            try await io { try $0.write(o.encode(profile: p), postDelay: 300) }
            options = o
        }
    }

    func applyLight(_ s: LightSetting, side: Bool) async {
        await run(side ? "设置侧灯" : "设置灯效") {
            try await io { try $0.write(s.encode(side: side), postDelay: 300) }
            if side { sideLight = s } else { light = s }
        }
    }

    func applyDebounce(_ v: UInt8) async {
        // 固件去抖计数器从 0 减一会回绕成 255，按键要再等约 256 次扫描（≈0.6 秒）才生效，所以最小只允许 1
        let v = max(v, 1)
        await run("设置去抖动") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.setDebounce.rawValue, 0, v], checksum: .bit7), postDelay: 300) }
            debounce = v
        }
    }

    /// 原厂固件对 0x3A 要么不回显、要么原样留着哨兵，两种都算不支持
    private func probeModeSource() async -> ModeSourceState? {
        guard let r = try? await io({ try $0.query(ModeSourceState.query()) }) else { return nil }
        return ModeSourceState.decode(r)
    }

    func applyModeSource(_ s: ModeSource) async {
        await run("设置模式切换方式") {
            try await io { try $0.write(ModeSourceState.set(s), postDelay: 300) }
            guard let back = await probeModeSource(), back.source == s else {
                throw NSError(domain: "RoyalKey", code: 3, userInfo: [NSLocalizedDescriptionKey: "键盘没有确认新设置"])
            }
            modeSource = back
        }
    }

    func applySleep(_ s: SleepTimes) async {
        await run("设置休眠时间") {
            try await io { try $0.write(s.encode(), postDelay: 300) }
            sleep = s
        }
    }

    // MARK: 改键

    func action(slot: Int) -> KeyAction {
        guard matrix.count >= slot * 4 + 4 else { return layout.defaultAction(slot: slot) }
        return KeyAction(bytes: Array(matrix[slot * 4 ..< slot * 4 + 4]))
    }

    func isRemapped(slot: Int) -> Bool {
        matrix.count >= slot * 4 + 4 && Array(matrix[slot * 4 ..< slot * 4 + 4]) != Array(layout.defaultMatrix[slot * 4 ..< slot * 4 + 4])
    }

    func remap(slot: Int, to action: KeyAction) async {
        var m = matrix
        guard m.count >= slot * 4 + 4 else { return }
        m.replaceSubrange(slot * 4 ..< slot * 4 + 4, with: action.bytes)
        await writeMatrix(m, what: "改键")
    }

    func resetAllKeys() async {
        await writeMatrix(layout.defaultMatrix, what: "恢复默认键位")
    }

    private func writeMatrix(_ m: [UInt8], what: String) async {
        let p = profile
        await run(what) {
            try await io { try $0.writeMatrix(profile: p, matrix: m) }
            // 读回来确认真的写进去了。不一致时再读一次，两次一样才当作键盘的真实状态，
            // 避免把读错的数据放进 matrix（下次改键会把它整张写回键盘）。
            var back = try await io { try $0.readMatrix(profile: p) }
            if Array(back.prefix(504)) != Array(m.prefix(504)) {
                let again = try await io { try $0.readMatrix(profile: p) }
                guard again == back else {
                    throw NSError(domain: "RoyalKey", code: 2, userInfo: [NSLocalizedDescriptionKey: "读回键位不稳定，请点“重新读取”"])
                }
                back = again
                matrix = back
                throw NSError(domain: "RoyalKey", code: 1, userInfo: [NSLocalizedDescriptionKey: "读回的键位和写入的不一致"])
            }
            matrix = back
        }
    }

    // MARK: 外观配色（只存在本机，按键盘序列号分别记）

    private var colorwayKey: String { "colorway-\(serial ?? (isSoC ? "soc" : "y98"))" }
    private var colorwayVersion = 0

    var colorway: KeyboardColorway {
        get {
            _ = colorwayVersion
            if let raw = UserDefaults.standard.string(forKey: colorwayKey), let c = KeyboardColorway(rawValue: raw) { return c }
            return isSoC ? .d98Black : .y98Pink
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: colorwayKey)
            colorwayVersion += 1
        }
    }

    // MARK: 配置档名称（只存在本机）

    func profileName(_ p: UInt8) -> String {
        let saved = UserDefaults.standard.string(forKey: "profileName\(p)") ?? ""
        return saved.isEmpty ? "配置档 \(p + 1)" : saved
    }

    func renameProfile(_ p: UInt8, to name: String) {
        UserDefaults.standard.set(name.trimmingCharacters(in: .whitespaces), forKey: "profileName\(p)")
        profileNamesVersion += 1
    }

    /// 改名后让界面刷新
    var profileNamesVersion = 0

    // MARK: 备份 / 恢复

    var isConnected: Bool { status == .ready }

    func makeBackup() async -> KeyboardBackup? {
        var result: KeyboardBackup?
        await run("备份配置", success: nil) {
            var profiles: [KeyboardBackup.Profile] = []
            for p in 0..<Self.profileCount {
                let rr = try await io { try $0.query(Proto.query(.getReportRate, [p])) }
                let op = try await io { try $0.query(Proto.query(.getKBOption, [p])) }
                let m = try await io { try $0.readMatrix(profile: p) }
                profiles.append(.init(index: Int(p), name: profileName(p),
                                      reportRate: Proto.reportRates.first { $0.code == rr[2] }?.hz ?? 1000,
                                      options: KBOptions.decode(op), matrix: m))
            }
            result = KeyboardBackup(deviceID: deviceID ?? 0, firmware: Int(firmware ?? 0), date: .now,
                                    profiles: profiles, light: light, sideLight: sideLight,
                                    debounce: debounce, sleep: sleep)
        }
        return result
    }

    func restore(_ b: KeyboardBackup) async {
        let current = profile
        await run("恢复配置", success: "配置已恢复") {
            for prof in b.profiles where prof.index < Int(Self.profileCount) {
                let p = UInt8(prof.index)
                guard let code = Proto.reportRates.first(where: { $0.hz == prof.reportRate })?.code else { continue }
                try await io { try $0.write(Proto.packet([Proto.Cmd.setReportRate.rawValue, p, code], checksum: .bit7), postDelay: 500) }
                try await io { try $0.write(prof.options.encode(profile: p)) }
                if prof.matrix.count >= 504 {
                    try await io { try $0.writeMatrix(profile: p, matrix: prof.matrix) }
                }
                renameProfile(p, to: prof.name == "配置档 \(p + 1)" ? "" : prof.name)
            }
            try await io { try $0.write(b.light.encode(side: false)) }
            try await io { try $0.write(b.sideLight.encode(side: true)) }
            try await io { try $0.write(Proto.packet([Proto.Cmd.setDebounce.rawValue, 0, max(b.debounce, 1)], checksum: .bit7)) }
            try await io { try $0.write(b.sleep.encode()) }
            profile = current
        }
        await reloadAll()
    }

    func factoryReset() async {
        await run("恢复出厂设置") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.reset.rawValue], checksum: .bit7), postDelay: 1500) }
        }
        await reloadAll()
    }
}
