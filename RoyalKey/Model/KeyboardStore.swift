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

    var profile: UInt8 = 0
    var reportRate = 1000
    var options = KBOptions()
    var light = LightSetting()
    var sideLight = LightSetting()
    var debounce: UInt8 = 5
    var sleep = SleepTimes()
    /// 当前配置档的键位表（512 字节）
    var matrix: [UInt8] = []

    private(set) var busy = false
    var lastError: String?
    var toast: String?

    let layout = KeyboardLayout.y98
    static let profileCount: UInt8 = 3
    static let expectedDeviceID = 634

    @ObservationIgnored private let monitor = HIDMonitor()
    @ObservationIgnored private var device: KeyboardDevice?

    init() {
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

    private func run(_ what: String, _ body: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await body()
            lastError = nil
        } catch {
            lastError = "\(what)失败：\(error.localizedDescription)"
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
        await run("切换配置档") {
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
            try await io { try $0.write(o.encode(profile: p), postDelay: 100) }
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
        await run("设置去抖动") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.setDebounce.rawValue, 0, v], checksum: .bit7), postDelay: 100) }
            debounce = v
        }
    }

    func applySleep(_ s: SleepTimes) async {
        await run("设置休眠时间") {
            try await io { try $0.write(s.encode(), postDelay: 100) }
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
            // 读回来确认真的写进去了
            let back = try await io { try $0.readMatrix(profile: p) }
            matrix = back
            if Array(back.prefix(504)) != Array(m.prefix(504)) {
                throw NSError(domain: "RoyalKey", code: 1, userInfo: [NSLocalizedDescriptionKey: "读回的键位和写入的不一致"])
            }
        }
    }

    func factoryReset() async {
        await run("恢复出厂设置") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.reset.rawValue], checksum: .bit7), postDelay: 1500) }
        }
        await reloadAll()
    }
}
