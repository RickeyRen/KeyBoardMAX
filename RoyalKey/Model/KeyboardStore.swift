import AppKit
import IOKit.hid
import Observation
import os

private let log = Logger(subsystem: "com.renjiawei.royalkey", category: "device")

@MainActor
@Observable
final class KeyboardStore {
    enum Status: Equatable {
        case searching
        case loading
        case ready
        case failed(String)
    }

    private(set) var status: Status = .searching { didSet { debugDump() } }

    /// 调试：-debugStatusFile <路径> 时把连接状态写进这个文件（截不了图时排查连接用）
    func debugDump(_ extra: String = "") {
        guard let path = UserDefaults.standard.string(forKey: "debugStatusFile") else { return }
        let line = "\(Date()) status=\(status) receiver=\(viaReceiver) waiting=\(receiverWaiting) fw=\(firmware.map { String($0, radix: 16) } ?? "-") id=\(deviceID.map(String.init) ?? "-") battery=\(battery.map { "\($0.level)/\($0.state)" } ?? "-") patch=\(firmwarePatch.map(String.init) ?? "-") \(extra)\n"
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
    }
    private(set) var firmware: UInt16?
    private(set) var deviceID: Int?
    /// 有线连着时配置接口的 USB 产品 ID（刷机前用它再核对一次主板）
    private(set) var productID: Int?
    /// USB 序列号，用来区分几把同型号的键盘（各自记住配色）
    private(set) var serial: String?
    /// USB 连接速度（IORegistry 的 USBSpeed：0 低速、1 全速、2 高速、3 超高速）
    private(set) var usbSpeed: Int?
    /// 经 2.4G 接收器连着（键盘拨在 2.4G）：能改设置、能看电量；不能刷机（刷机要插线、拨到有线）
    private(set) var viaReceiver = false
    /// 接收器插着，但键盘没连上它（关机、拨在别的模式、或者没配对）
    private(set) var receiverWaiting = false
    /// 电量（GET_BATTERY 0x83）：level = [1]，state = [2]（0 用电池、1 充电中、2 已充满；有线时固件固定回 1）。
    /// 只在经接收器连着时有意义：插线、有线模式下电量字节不更新
    private(set) var battery: (level: Int, state: Int)?

    var profile: UInt8 = 0
    var reportRate = 1000
    var options = KBOptions()
    var light = LightSetting()
    var sideLight = LightSetting()
    var debounce: UInt8 = 5
    var sleep = SleepTimes()
    /// 模式切换方式；nil = 固件不支持（原厂固件）
    var modeSource: ModeSourceState?
    /// 增强固件版本：nil = 原厂固件，0 = 早期增强固件（没有版本号），1、2… = 带版本号的增强固件
    private(set) var firmwarePatch: Int?
    /// 当前配置档的键位表（512 字节）
    var matrix: [UInt8] = []

    /// 正在进行的写入数。用计数不用 Bool：两个写入重叠时，先结束的那个不能把“忙”提前清掉
    private var busyCount = 0
    var busy: Bool { busyCount > 0 }
    var lastError: String?
    var toast: String?

    /// 老版和 SoC 版主板的键位表槽位排法不一样（见 KeyboardLayout.y98SoC）
    var layout: KeyboardLayout { isSoC ? .y98SoC : .y98 }
    static func layout(deviceID: Int?) -> KeyboardLayout { deviceID == 909 || deviceID == 2487 ? .y98SoC : .y98 }
    nonisolated static let profileCount: UInt8 = 3
    /// 634 = Y98 老版（yc400）；2486 = D98 老版（原厂驱动里接收器那条配置用的编号）；909 = Y98 SoC 版、2487 = D98 SoC 版（yc500，同一块板子）
    static let knownDeviceIDs: Set<Int> = [634, 2486, 909, 2487]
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
        let isReceiver = HIDMonitor.isReceiver(dev)
        // 接收器和有线同时在：有线优先（拨到有线以后接收器那头的键盘就掉线了）
        if let d = device {
            guard viaReceiver, !isReceiver else { return }
            log.notice("wired keyboard attached, dropping receiver")
            receiverTask?.cancel()
            d.close()
            device = nil
        }
        // 0x2420 接收器：应答在 128 字节 Feature 报告的后半
        let kd = KeyboardDevice(device: dev, splitReply: isReceiver && (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) == 0x2420)
        let r = kd.open()
        guard r == kIOReturnSuccess else {
            openFailed = true
            status = .failed(String(format: "IOHIDDeviceOpen 0x%08X", r))
            return
        }
        openFailed = false
        device = kd
        connection += 1
        viaReceiver = isReceiver
        receiverWaiting = false
        battery = nil
        log.notice("attach pid=\(IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0, privacy: .public) phase=\(String(describing: self.flashPhase), privacy: .public)")
        serial = IOHIDDeviceGetProperty(dev, kIOHIDSerialNumberKey as CFString) as? String
        productID = isReceiver ? nil : IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int
        usbSpeed = IORegistryEntrySearchCFProperty(IOHIDDeviceGetService(dev), kIOServicePlane, "USBSpeed" as CFString, kCFAllocatorDefault,
                                                   IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
        debugDump("attach maxFeature=\(IOHIDDeviceGetProperty(dev, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int ?? -1) maxOut=\(IOHIDDeviceGetProperty(dev, kIOHIDMaxOutputReportSizeKey as CFString) as? Int ?? -1) page=\(IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1) usage=\(IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1)")
        if isReceiver { startReceiverLoop() } else { Task { await initialLoad() } }
    }

    @ObservationIgnored private var receiverTask: Task<Void, Never>?

    /// 找到了键盘但打不开它的配置接口（被原厂驱动或别的程序独占、权限）：这时“重试”要重新打开设备，不是重读设置
    private(set) var openFailed = false

    /// 失败页的“重试”：设备都没打开就重新找一遍、重新打开；打开了就重读设置
    func retryConnect() async {
        guard device == nil else { await reloadAll(); return }
        let devs = monitor.currentDevices()
        guard let dev = devs.first(where: { !HIDMonitor.isReceiver($0) }) ?? devs.first else {
            openFailed = false
            status = .searching
            return
        }
        attach(dev)
    }

    /// 经接收器：键盘可能还没连上（关机 / 没拨到 2.4G），读不到就每 3 秒重试；连上以后每 30 秒刷新一次电量
    private func startReceiverLoop() {
        receiverTask?.cancel()
        receiverTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.viaReceiver, self.device != nil else { return }
                if self.status != .ready, !self.isFlashing {
                    await self.reloadAll(quiet: self.receiverWaiting)
                    if self.status != .ready {
                        self.receiverWaiting = true
                        self.status = .searching
                        try? await Task.sleep(for: .seconds(3))
                        continue
                    }
                    self.receiverWaiting = false
                } else if !self.busy {
                    await self.refreshBattery()
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    @ObservationIgnored private var batteryMisses = 0

    /// 经接收器每分钟读一次电量，顺便看键盘还在不在：连着两次没回应（关机、休眠、拨到别的模式）就退回“等键盘连上”，
    /// 不再显示已连接和一个过时的电量
    func refreshBattery() async {
        guard viaReceiver else { return }
        let gen = connection
        do {
            let r = try await io { try $0.query(Proto.query(.getBattery)) }
            guard gen == connection else { return }
            battery = (Int(r[1]), Int(r[2]))
            batteryMisses = 0
        } catch {
            guard gen == connection, !busy, !isFlashing else { return }
            batteryMisses += 1
            if batteryMisses >= 2 {
                batteryMisses = 0
                battery = nil
                receiverWaiting = true
                status = .searching
            }
        }
    }

    private func remove(_ dev: IOHIDDevice) {
        guard let d = device, d.device == dev else { return }
        receiverTask?.cancel()
        viaReceiver = false
        receiverWaiting = false
        battery = nil
        log.notice("remove phase=\(String(describing: self.flashPhase), privacy: .public)")
        d.close()
        device = nil
        connection += 1
        status = .searching
        firmware = nil
        deviceID = nil
        productID = nil
        firmwarePatch = nil
        modeSource = nil
        debugDump("removed")
        // 有线插着时接收器被跳过了；有线拔掉（拨回 2.4G）后接着用一直插着的接收器
        if !isFlashing, !restoring, let r = monitor.currentDevices().first(where: { $0 != dev && HIDMonitor.isReceiver($0) }) {
            attach(r)
        }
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
        busyCount += 1
        defer { busyCount -= 1 }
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

    /// 每次插上 / 拔掉加一：读到一半键盘没了，旧的读取结果不能再改状态（拔线后应该显示“未连接”，不是“通信失败”）
    @ObservationIgnored private var connection = 0

    /// quiet：经接收器等键盘连上时的探测，不在“正在读取”和“等待连接”之间来回闪
    func reloadAll(quiet: Bool = false) async {
        guard device != nil else { return }
        let gen = connection
        let started = Date()
        if !quiet { status = .loading }
        do {
            let rev = try await io { try $0.query(Proto.query(.getRev)) }
            firmware = UInt16(rev[2]) << 8 | UInt16(rev[1])
            let info = try await io { try $0.query(Proto.query(.getInfo)) }
            deviceID = Int(info[2]) << 8 | Int(info[1])
            // 接收器在键盘没连上时可能回空包：读不出版本 / 设备号就当没连上
            if viaReceiver, firmware == 0 || deviceID == 0 { throw HIDError.disconnected }
            // 不是御斧 Y98 / D98（社区测试的别家键盘，或者不认识的同方案键盘）：配置格式和键位排法都不一样，
            // 只读版本号、设备号、增强固件版本，不读也不写任何设置
            if isForeign {
                if !viaReceiver, let m = experimentalModel, productID == m.appPID { FlashRecords.rememberConnected(experimental: m) }
                modeSource = nil
                firmwarePatch = nil
                if !viaReceiver, let r = try? await io({ try $0.query(ModeSourceState.query()) }) { firmwarePatch = ModeSourceState.patchVersion(r) }
                guard gen == connection else { return }
                status = .ready
                return
            }
            // 记下这台电脑上最近连过的主板：键盘停在刷机模式（没有设备号可读）时据此认是哪一把
            if !viaReceiver, let fw = ImprovedFirmware.forDevice(deviceID), productID == fw.appPID {
                FlashRecords.rememberConnected(fw, deviceID: deviceID ?? 0)
            }
            let prof = try await io { try $0.query(Proto.query(.getProfile)) }
            profile = min(prof[1], Self.profileCount - 1)
            // 先认增强固件版本：4.10.12 起经接收器才能分段读写键位表
            modeSource = await probeModeSource()
            device?.chunkedKeymap = (firmwarePatch ?? 0) >= Self.chunkedKeymapPatch
            try await loadProfileData()
            let deb = try await io { try $0.query(Proto.query(.getDebounce)) }
            debounce = deb[2]
            let sl = try await io { try $0.query(Proto.query(.getSleep)) }
            sleep = SleepTimes.decode(sl)
            if viaReceiver {
                let b = try await io { try $0.query(Proto.query(.getBattery)) }
                battery = (Int(b[1]), Int(b[2]))
            }
            guard gen == connection else { return }
            status = .ready
            log.notice("ready in \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
        } catch {
            guard gen == connection, device != nil else { return }
            if !quiet { status = .failed(error.localizedDescription) }
        }
    }

    /// 和配置档相关的设置：回报率、选项、灯效、键位
    private func loadProfileData() async throws {
        let p = profile
        // 先清掉上一个配置档的键位：中途读失败时不能留着旧配置档的键位冒充这个配置档（下一次改键会把它整张写进来）
        matrix = []
        let rr = try await io { try $0.query(Proto.query(.getReportRate, [p])) }
        reportRate = Proto.reportRates.first { $0.code == rr[2] }?.hz ?? 1000
        let op = try await io { try $0.query(Proto.query(.getKBOption, [p])) }
        options = KBOptions.decode(op)
        let l = try await io { try $0.query(Proto.query(.getLight)) }
        light = LightSetting.decode(l) ?? light
        let s = try await io { try $0.query(Proto.query(.getSideLight)) }
        sideLight = LightSetting.decode(s) ?? sideLight
        // 经 2.4G 接收器：4.10.12 以前的固件读不全键位表（KeyboardDevice.readMatrix），不读，改键页提示插线
        matrix = keymapAvailable ? try await io { try $0.readMatrix(profile: p) } : []
        if UserDefaults.standard.bool(forKey: "debugDumpMatrix") { debugDump("matrix p\(p): " + matrix.map { String(format: "%02x", $0) }.joined()) }
    }

    /// 增强固件从这一版起有分段读写键位表的命令（tools/patch_keychunk.py），经 2.4G 接收器也能改键
    static let chunkedKeymapPatch = 12

    /// 经 2.4G 接收器连着、固件又早于 4.10.12 时键位表读不了：不能改键，键盘身份也只能记在本机
    var keymapAvailable: Bool { !viaReceiver || (firmwarePatch ?? 0) >= Self.chunkedKeymapPatch }

    // MARK: 写入

    func switchProfile(_ p: UInt8) async {
        guard p != profile, canConfigure else { return }
        let tag = boardTag
        await run("切换配置档", success: "已切换到\(profileName(p))") {
            let pkt = Proto.packet([Proto.Cmd.setProfile.rawValue, p], checksum: .bit7)
            try await io { try $0.write(pkt, postDelay: 300) }
            profile = p
            try await loadProfileData()
            // 以前旧款主板只写进了激活的配置档：切过来发现这个配置档没有身份标记，就补上（现在它是激活的，能写）
            if let tag, boardTag == nil, !isSoC, keymapAvailable {
                let m = stamped(matrix, tag: tag)
                try await io { try $0.writeMatrix(profile: p, matrix: m) }
                matrix = try await io { try $0.readMatrix(profile: p) }
            }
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

    /// 重新读当前配置档的键盘选项（灯光总开关等）。键盘上按 Fn 组合键改了这些设置不会通知驱动，进灯光页时读一次
    func refreshOptions() async {
        guard status == .ready else { return }
        let p = profile
        if let op = try? await io({ try $0.query(Proto.query(.getKBOption, [p])) }) { options = KBOptions.decode(op) }
    }

    /// 打开被键盘上的灯光开关（旧款主板是 Fn + Delete）关掉的灯。
    /// 固件里这个开关是当前配置档选项的 bit4（侧灯 bit5），外加全局字节 0x1C 记“是被开关关掉的”；
    /// Fn + Delete 再按一次时看 0x1C 决定开还是关，所以开灯时两个都清掉，键盘上的开关下次按才是“关”
    func turnLightsOn(side: Bool) async {
        var o = options
        if side { o.sideLightOff = false } else { o.lightOff = false; o.raw4 = 0 }
        let p = profile, packet = o.encode(profile: p), new = o
        await run(side ? "打开侧灯" : "打开灯光", success: side ? "侧灯已打开" : "灯光已打开") {
            try await io { try $0.write(packet, postDelay: 300) }
            options = new
        }
        await refreshOptions()
    }

    @discardableResult
    func applyLight(_ s: LightSetting, side: Bool) async -> Bool {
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

    /// 原厂固件对 0x3A 要么不回显、要么原样留着哨兵，两种都算不支持。顺便读出增强固件版本号
    private func probeModeSource() async -> ModeSourceState? {
        let r: [UInt8]
        do { r = try await io({ try $0.query(ModeSourceState.query()) }) } catch {
            debugDump("0x3A failed: \(error.localizedDescription)")
            firmwarePatch = nil; return nil
        }
        debugDump("0x3A reply: " + r.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " "))
        firmwarePatch = ModeSourceState.patchVersion(r)
        // 调试用：-debugStockFirmware YES 让驱动把这把键盘当成原厂固件显示（只影响界面，不改键盘）
        if UserDefaults.standard.bool(forKey: "debugStockFirmware") { firmwarePatch = nil; return nil }
        return ModeSourceState.decode(r)
    }

    /// 读一次扫键计数器（性能监控用）；固件不支持、没连接或正在写入时返回 nil
    func readScanCount() async -> UInt32? {
        guard isConnected, !busy, let r = try? await io({ try $0.query(ModeSourceState.query()) }) else { return nil }
        return ModeSourceState.scanCount(r)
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
        let m = stamped(m)   // 改键、恢复默认键位都不能把身份标记冲掉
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

    // MARK: 键盘身份（是哪一把）
    //
    // 几把旧款主板刷的是同一份固件：设备号、固件版本、USB 名字都一样，也没有序列号，USB 层面分不出来。
    // 所以把“这是哪一把”写进键盘自己的键位表：第 17 列第 0 行是右上角拨杆的位置，电路板上没有按键，
    // 原厂和我们的固件都不会读到它。三个配置档都写一份，换电脑、拔插、切配置档都还在。

    /// 身份标记所在的键位槽（4 字节：FE 'R' 'K' 编号）
    static let tagSlot = 102
    private static let tagMagic: [UInt8] = [0xFE, 0x52, 0x4B]
    private static let tagCodes: [KeyboardColorway: UInt8] = [.y98Pink: 1, .y98Yellow: 2, .d98White: 3, .d98Black: 4]

    /// 从当前键位表读出的身份；nil = 还没标记过
    var boardTag: KeyboardColorway? {
        let o = Self.tagSlot * 4
        // 经接收器读不了键位表（4.10.12 以前）时用本机按接收器记的
        guard matrix.count >= o + 4, Array(matrix[o ..< o + 3]) == Self.tagMagic else { return viaReceiver ? receiverTag : nil }
        return Self.tagCodes.first { $0.value == matrix[o + 3] }?.key
    }

    /// 经接收器连着时读不到键位表里的标记：按接收器记在本机（一个接收器只配一把键盘）
    private var receiverKey: String { "colorway-receiver-\(serial ?? "2420")" }
    private var receiverTagVersion = 0
    private var receiverTag: KeyboardColorway? {
        _ = receiverTagVersion
        return UserDefaults.standard.string(forKey: receiverKey).flatMap(KeyboardColorway.init(rawValue:))
    }

    /// 旧款主板有三把（粉色 Y98、白色 D98、黑色 D98），没标记过就得问用户；SoC 主板只有黄色 Y98 一把
    var needsIdentify: Bool { status == .ready && !isSoC && boardTag == nil && pendingTag == nil && !isFlashing }

    /// 正在写入的身份（写入要几秒，先让界面切过去）
    private var pendingTag: KeyboardColorway?

    /// 键位表里补上身份标记（写键位前都过一遍）
    private func stamped(_ m: [UInt8], tag: KeyboardColorway? = nil) -> [UInt8] {
        guard let t = tag ?? pendingTag ?? boardTag, let code = Self.tagCodes[t], m.count >= Self.tagSlot * 4 + 4 else { return m }
        var m = m
        m.replaceSubrange(Self.tagSlot * 4 ..< Self.tagSlot * 4 + 4, with: Self.tagMagic + [code])
        return m
    }

    /// 切换键盘的激活配置档（不改界面状态）。
    /// 旧款主板只会把键位、回报率、选项写进“当前激活”的配置档，带别的配置档号的写入命令会被忽略
    /// （2026-12-01 白色 D98 实测；读不受影响），所以写别的配置档之前要先切过去。
    private func activate(_ p: UInt8) async throws {
        let pkt = Proto.packet([Proto.Cmd.setProfile.rawValue, p], checksum: .bit7)
        try await io { try $0.write(pkt, postDelay: 300) }
    }

    /// 把身份写进键盘的三个配置档
    private var socColorwayKey: String { "colorway-soc-\(deviceID ?? 0)" }

    func identify(as c: KeyboardColorway) async {
        guard isConnected, !isForeign, !busy, !isFlashing else { return }
        if !keymapAvailable {
            UserDefaults.standard.set(c.rawValue, forKey: receiverKey)
            receiverTagVersion += 1
            showToast("已记住：\(c.title)（2.4G 下记在这台电脑上）")
            return
        }
        pendingTag = c
        defer { pendingTag = nil }
        let current = profile
        await run("记住这把键盘", success: "已记住：\(c.title)") {
            var switched = false
            defer { if switched { Task { try? await self.activate(current) } } }
            for p in 0..<Self.profileCount {
                let m = try await io { try $0.readMatrix(profile: p) }
                let new = stamped(m, tag: c)
                guard new != m else { continue }
                if p != current { try await activate(p); switched = true }
                try await io { try $0.writeMatrix(profile: p, matrix: new) }
                let back = try await io { try $0.readMatrix(profile: p) }
                guard Array(back[Self.tagSlot * 4 ..< Self.tagSlot * 4 + 4]) == Array(new[Self.tagSlot * 4 ..< Self.tagSlot * 4 + 4]) else {
                    throw NSError(domain: "RoyalKey", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(profileName(p))的身份标记没写进去"])
                }
                if p == current { matrix = new }
            }
            if switched { try await activate(current); switched = false }
            let back = try await io { try $0.readMatrix(profile: current) }
            matrix = back
            guard boardTag == c else {
                throw NSError(domain: "RoyalKey", code: 2, userInfo: [NSLocalizedDescriptionKey: "读回的身份标记不对"])
            }
        }
    }

    // MARK: 外观配色：跟着键盘身份走

    var colorway: KeyboardColorway {
        get {
            if let t = pendingTag ?? boardTag { return t }
            // SoC 版不往键位表写身份（见 identify），选的配色只记在本机。909 是 Y98，2487 是 D98
            if isSoC {
                _ = receiverTagVersion
                if let raw = UserDefaults.standard.string(forKey: socColorwayKey), let c = KeyboardColorway(rawValue: raw) { return c }
                return deviceID == 2487 ? .d98Black : .y98Yellow
            }
            if let raw = UserDefaults.standard.string(forKey: "colorway-y98"), let c = KeyboardColorway(rawValue: raw) { return c }
            return .y98Pink
        }
        set {
            if isSoC {
                UserDefaults.standard.set(newValue.rawValue, forKey: socColorwayKey)
                receiverTagVersion += 1   // 让界面重新取 colorway
                return
            }
            // 在菜单里选配色 = 告诉驱动这是哪一把，写进键盘
            UserDefaults.standard.set(newValue.rawValue, forKey: "colorway-y98")
            Task { await identify(as: newValue) }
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

    /// 现在能不能读写这把键盘的配置：连着自家键盘、没有别的写入或刷机在进行。
    /// 别家键盘（社区测试）的配置格式不一样，备份、恢复、切换配置档都不能碰
    var canConfigure: Bool { isConnected && !isForeign && !busy && !isFlashing }

    /// 键位表应该有却没读到（读到一半失败）：改键页提示重新读取，不能拿空表去改
    var keymapMissing: Bool { isConnected && keymapAvailable && matrix.count < 504 }

    func makeBackup() async -> KeyboardBackup? {
        guard canConfigure || isFlashing else { return nil }   // 刷机流程自己会先备份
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

    /// 正在恢复备份：这期间有线断开时不改用接收器，等有线回来接着恢复
    @ObservationIgnored private var restoring = false

    /// 恢复里的一步：失败了就等键盘重新连上再重试这一步（每一步都可以重复执行）。
    /// 2026-12-02 三把旧款主板刷 4.10.13 后恢复配置时，连续写入中途 USB 都断开重连过几次（键盘没重启，扫键计数一直在涨），
    /// 原来一断就整个放弃，灯效等后面的设置没恢复
    private func restoreStep(_ name: String, _ body: () async throws -> Void) async throws {
        for attempt in 0..<4 {
            KeyboardDevice.debugNote("restore: \(name)")
            do { try await body(); return } catch {
                KeyboardDevice.debugNote("restore: \(name) failed (\(error.localizedDescription)), attempt \(attempt + 1)")
                guard attempt < 3 else { throw error }
                try await Task.sleep(for: .seconds(1.5))
                _ = await waitUntil(seconds: 25) { [self] in device != nil && status == .ready }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func restore(_ b: KeyboardBackup, activate target: UInt8? = nil) async {
        guard !isForeign else { return }
        do { try b.validate() } catch {
            lastError = "恢复配置失败：\(error.localizedDescription)"
            return
        }
        let current = target ?? profile
        // 备份来自另一种主板（老版 ↔ SoC 版）时，键位表按键名换到这把的槽位排法
        let source = Self.layout(deviceID: b.deviceID), here = layout
        let fitted: ([UInt8]) -> [UInt8] = { source.defaultMatrix == here.defaultMatrix ? $0 : source.convert($0, to: here) }
        restoring = true
        defer { restoring = false }
        await run("恢复配置", success: "配置已恢复") {
            for prof in b.profiles where prof.index < Int(Self.profileCount) {
                let p = UInt8(prof.index)
                guard let code = Proto.reportRates.first(where: { $0.hz == prof.reportRate })?.code else { continue }
                try await restoreStep("profile \(p)") {
                    try await activate(p)          // 旧款主板只写激活的配置档
                    try await io { try $0.write(Proto.packet([Proto.Cmd.setReportRate.rawValue, p, code], checksum: .bit7), postDelay: 500) }
                    try await io { try $0.write(prof.options.encode(profile: p)) }
                    if prof.matrix.count >= 504 {
                        let m = stamped(fitted(prof.matrix))   // 备份可能来自另一把键盘，身份保持这把的
                        try await io { try $0.writeMatrix(profile: p, matrix: m) }
                    }
                }
            }
            try await restoreStep("debounce/sleep") {
                try await io { try $0.write(Proto.packet([Proto.Cmd.setDebounce.rawValue, 0, max(b.debounce, 1)], checksum: .bit7)) }
                try await io { try $0.write(b.sleep.encode()) }
            }
            // 键盘忙（刚刷完机在整理配置、或增强固件的扫键中断占着 CPU）时偶尔会丢命令：读回核对键位，不对就重写
            for prof in b.profiles where prof.index < Int(Self.profileCount) && prof.matrix.count >= 504 {
                let p = UInt8(prof.index)
                let want = Array(stamped(fitted(prof.matrix)).prefix(504))
                try await restoreStep("verify p\(p)") {
                    if Array(try await io { try $0.readMatrix(profile: p) }.prefix(504)) == want { return }
                    log.notice("restore: profile \(p) matrix mismatch, rewriting")
                    KeyboardDevice.debugNote("restore: p\(p) matrix mismatch, rewriting")
                    try await activate(p)
                    try await Task.sleep(for: .milliseconds(500))
                    try await io { try $0.writeMatrix(profile: p, matrix: want) }
                    guard Array(try await io { try $0.readMatrix(profile: p) }.prefix(504)) == want else {
                        throw NSError(domain: "RoyalKey", code: 4, userInfo: [NSLocalizedDescriptionKey: "配置档 \(p + 1) 的键位没写进去"])
                    }
                }
            }
            try await restoreStep("activate \(current)") {
                try await activate(current)
                try await Task.sleep(for: .milliseconds(500))
                let prof = try await io { try $0.query(Proto.query(.getProfile)) }
                guard prof[1] == current else {
                    throw NSError(domain: "RoyalKey", code: 5, userInfo: [NSLocalizedDescriptionKey: "没切回配置档 \(current + 1)"])
                }
            }
            profile = current
            // 配置档名字只记在本机：键盘那边都写好了再改，恢复到一半失败时侧栏不会显示成已经恢复的样子
            for prof in b.profiles { renameProfile(UInt8(prof.index), to: prof.name == "配置档 \(prof.index + 1)" ? "" : prof.name) }
            // 灯效跟着激活的配置档存（2026-12-02 黑色 D98：在别的配置档激活时写，刷机后配置档 1 留下了默认的波浪），
            // 备份里是备份时激活档的灯效，切回那个配置档以后再写；写完读回核对，不对就重写
            try await restoreStep("light") {
                try await io { try $0.write(b.light.encode(side: false)) }
                try await io { try $0.write(b.sideLight.encode(side: true)) }
                let l = try await io { try $0.query(Proto.query(.getLight)) }
                let s = try await io { try $0.query(Proto.query(.getSideLight)) }
                guard LightSetting.decode(l)?.mode == b.light.mode, LightSetting.decode(s)?.mode == b.sideLight.mode else {
                    throw NSError(domain: "RoyalKey", code: 6, userInfo: [NSLocalizedDescriptionKey: "灯效没写进去"])
                }
            }
            KeyboardDevice.debugNote("restore: done")
        }
        await reloadAll()
    }

    func factoryReset() async {
        await run("恢复出厂设置") {
            try await io { try $0.write(Proto.packet([Proto.Cmd.reset.rawValue], checksum: .bit7), postDelay: 1500) }
        }
        await reloadAll()
    }

    // MARK: 刷增强固件

    enum FlashPhase: Equatable {
        case idle
        case preparing
        case backingUp
        case enteringBoot
        case waitingBoot
        case writing(sent: Int, total: Int)
        case finishing
        case rebooting
        case restoring
        /// 社区测试第 2 阶段：等用户拔线、按住 Esc 再插上
        case waitingEsc
        case done(String)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .idle, .done, .failed: false
            default: true
            }
        }
    }

    private(set) var flashPhase: FlashPhase = .idle
    var isFlashing: Bool { flashPhase.isActive }
    /// 刷机前自动备份存到哪（恢复失败时用户可以在设置页手动导入）
    private(set) var lastFlashBackup: URL?

    /// 这把键盘能刷的增强固件
    var improvedFirmware: ImprovedFirmware? { ImprovedFirmware.forDevice(deviceID) }

    /// 多久扫一遍键盘（毫秒，实测值）：刷了当前增强固件用改进后的，否则用原厂的。去抖动的时长 = 次数 × 这个
    var scanMs: Double {
        guard let fw = improvedFirmware else { return 2.5 }
        return (firmwarePatch ?? -1) >= fw.fasterSince ? fw.improved.scanMs : fw.stock.scanMs
    }

    /// 去抖动大约多少毫秒
    var debounceMs: Double { Double(debounce) * scanMs }

    /// 显示用的固件版本：原厂 1.09；增强固件 1.09.1（原厂版本.修订号）；早期增强固件没有修订号，显示原厂版本
    var firmwareVersionText: String? {
        guard let fw = firmware else { return nil }
        let base = String(format: "%X.%02X", fw >> 8, fw & 0xFF)
        if let n = firmwarePatch, n > 0 { return "\(base).\(n)" }
        return base
    }

    func clearFlashResult() { if !isFlashing { flashPhase = .idle } }

    /// 刷入增强固件。
    /// - 正常：备份全部配置（同时存到磁盘）→ 进刷机模式写入 → 等键盘重启回来、读到新版本号 → 恢复配置和三模切换方式。
    ///   刷机会把键盘里的设置恢复成固件默认值（固件镜像包含配置页），所以一定要先备份。
    /// - 救砖（`rescue`）：键盘已经停在刷机模式、没有正常接口，没法备份，直接写入。
    func flashImproved(_ fw: ImprovedFirmware, release: FirmwareRelease, rescue: Bool = false) async {
        guard !isFlashing else { return }
        // 防刷错：连着的键盘（设备号 + USB 产品 ID）必须是这块主板；救砖时由固件页先认出主板、用户确认过
        if !rescue {
            guard !viaReceiver else {
                flashPhase = .failed("经 2.4G 接收器不能刷机：请插上 USB 线、把键盘拨到有线再刷")
                return
            }
            guard isConnected, let id = deviceID, fw.deviceIDs.contains(id), productID == fw.appPID else {
                flashPhase = .failed("这把键盘（设备号 \(deviceID.map(String.init) ?? "未知")）不是\(fw.title)，不能刷这份固件，已停止")
                return
            }
        }
        guard release.minDriverBuild <= FirmwareUpdates.driverBuild else {
            flashPhase = .failed(FirmwareUpdateError.needsNewerDriver(release.minDriverBuild).localizedDescription)
            return
        }
        // 取原厂底包（缓存或下载）→ 打补丁 → 核对结果，全部通过才往下走
        flashPhase = .preparing
        let image: FirmwareImage
        do {
            let stock = try await StockFirmware.load(fw)
            image = try release.build(for: fw, stock: stock)
        } catch {
            flashPhase = .failed("没有刷机：\(error.localizedDescription)")
            return
        }

        var backup: KeyboardBackup?
        var savedSource: ModeSource?
        // 刷机会把配置页重置成镜像里的默认值（激活配置档变成 2）：恢复完切回刷机前用的配置档
        let savedProfile = profile
        if !rescue {
            flashPhase = .backingUp
            guard let b = await makeBackup() else {
                flashPhase = .failed("备份配置失败，没有刷机。\(lastError ?? "")")
                return
            }
            do {
                lastFlashBackup = try saveFlashBackup(b)
            } catch {
                flashPhase = .failed("备份文件存不下来，没有刷机：\(error.localizedDescription)")
                return
            }
            backup = b
            savedSource = modeSource?.source
        }

        let dev = rescue ? nil : device
        // 刷到一半断了的话，键盘会停在刷机模式：记下是哪块主板，救砖时直接认出来
        FlashRecords.beginFlash(fw, deviceID: deviceID, version: release.version)
        flashPhase = rescue ? .waitingBoot : .enteringBoot
        do {
            _ = try await Task.detached(priority: .userInitiated) { [weak self] in
                try FirmwareFlasher.flash(image, bootPID: fw.bootPID,
                                          enterBoot: dev.map { d in { try d.sendOnly($0) } },
                                          progress: { step in
                    Task { @MainActor in self?.flashStep(step) }
                })
            }.value
        } catch {
            flashPhase = .failed("刷机没完成：\(error.localizedDescription)\n键盘多半停在刷机模式，几秒内这一页会出现“救砖”按钮。没出现的话：关掉键盘电源开关、拔线等 3 秒，按住 Esc 插上线。")
            return
        }

        flashPhase = .rebooting
        let ok = await waitUntil(seconds: 60) { [self] in status == .ready && firmwarePatch == release.version }
        guard ok else {
            let now = firmwarePatch.map { $0 == 0 ? "早期增强固件" : "增强固件 \(firmwareVersionText ?? "")" } ?? (isConnected ? "原厂固件" : "键盘没回来")
            flashPhase = .failed("写入完成了，但键盘重启后没读到新固件版本（现在：\(now)）。可以再刷一次；配置备份在 \(lastFlashBackup?.lastPathComponent ?? "—")。")
            return
        }
        FlashRecords.endFlash()
        let verText = fw.versionString(release.version)

        if let backup {
            flashPhase = .restoring
            lastError = nil
            await restore(backup, activate: savedProfile)
            if let savedSource {
                // 恢复完 reloadAll 刚结束，偶尔会碰上键盘短暂不在线：等就绪、失败再试，最多 3 次
                for _ in 0..<3 {
                    _ = await waitUntil(seconds: 20) { [self] in status == .ready }
                    if modeSource?.source == savedSource { lastError = nil; break }
                    lastError = nil
                    await applyModeSource(savedSource)
                    if lastError == nil { break }
                    log.notice("applyModeSource failed: \(self.lastError ?? "", privacy: .public)")
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            if let e = lastError {
                flashPhase = .failed("增强固件 \(verText) 已刷入，但恢复配置时出错：\(e)。备份文件：\(lastFlashBackup?.path ?? "—")")
                return
            }
        }
        flashPhase = .done(backup == nil ? "已刷入增强固件 \(verText)" : "已刷入增强固件 \(verText)，原来的配置已恢复")
    }

    // MARK: 社区测试（别家键盘的实验性固件）

    /// 连着的键盘不是御斧 Y98 / D98
    var isForeign: Bool { deviceID.map { !Self.knownDeviceIDs.contains($0) } ?? false }

    /// 连着的键盘在社区测试目录里
    var experimentalModel: ExperimentalModel? { isForeign ? ExperimentalCatalog.bundled.model(deviceID: deviceID) : nil }

    @ObservationIgnored private var escWaitCancelled = false

    /// 刷社区测试的固件（原厂 / 救砖入口测试版 / 增强固件）。不备份、不恢复配置：别家键盘的配置格式我们不认识，刷完是出厂设置。
    /// `rescue`：键盘停在刷机模式（救砖），由社区测试页先认出型号、用户确认过。成功返回 true
    @discardableResult
    func flashExperimental(_ m: ExperimentalModel, stage: ExperimentalModel.Stage, rescue: Bool = false) async -> Bool {
        guard !isFlashing else { return false }
        func fail(_ msg: String) -> Bool {
            flashPhase = .failed(msg)
            CommunityTests.update(m.devID) { $0.problems.append("\(Date.now.formatted(.iso8601)) \(stage.title)：\(msg)") }
            return false
        }
        if !rescue {
            guard !viaReceiver else { return fail("经 2.4G 接收器不能刷机：请插上 USB 线、把键盘拨到有线再刷") }
            guard isConnected, deviceID == m.devID, productID == m.appPID else {
                flashPhase = .failed("连着的键盘（设备号 \(deviceID.map(String.init) ?? "未知")）不是 \(m.name)，已停止")
                return false
            }
        }
        // 一步步来：前一阶段没通过不让刷后一阶段
        let rec = CommunityTests.record(m.devID)
        if stage == .rescue, rec.stockFlashed == nil { return fail("先完成第 1 阶段（刷回原厂固件）") }
        if stage == .full, rec.rescueEntered == nil { return fail("先完成第 2 阶段（验证救砖入口）") }

        flashPhase = .preparing
        let image: FirmwareImage
        do {
            let stock = try await StockFirmware.load(name: m.stock, sha256: m.stockSHA256)
            image = try m.image(stage, stock: stock)
        } catch {
            return fail("没有刷机：\(error.localizedDescription)")
        }

        let dev = rescue ? nil : device
        FlashRecords.beginFlash(experimental: m, stage: stage)
        flashPhase = rescue ? .waitingBoot : .enteringBoot
        do {
            _ = try await Task.detached(priority: .userInitiated) { [weak self] in
                try FirmwareFlasher.flash(image, bootPID: m.bootPID,
                                          enterBoot: dev.map { d in { try d.sendOnly($0) } },
                                          progress: { step in
                    Task { @MainActor in self?.flashStep(step) }
                })
            }.value
        } catch {
            return fail("刷机没完成：\(error.localizedDescription)\n键盘可能停在刷机模式：拔线等 3 秒再插上，回到这一页点“刷回原厂固件（救砖）”。")
        }

        flashPhase = .rebooting
        let wantPatch = stage == .full ? m.full.version : nil
        let ok = await waitUntil(seconds: 60) { [self] in
            status == .ready && deviceID == m.devID && firmware.map(Int.init) == m.stockVersion && firmwarePatch == wantPatch
        }
        guard ok else {
            let now = isConnected ? "设备号 \(deviceID.map(String.init) ?? "?")、版本 \(firmwareVersionText ?? "?")\(firmwarePatch.map { "（增强 \($0)）" } ?? "")" : "键盘没回来"
            return fail("写入完成了，但键盘重启后和预期不一样（现在：\(now)）")
        }
        FlashRecords.endFlash()
        CommunityTests.update(m.devID) { r in
            switch stage {
            case .stock: r.stockFlashed = .now
            case .rescue: r.rescueFlashed = .now
            case .full: r.fullFlashed = .now
            }
        }
        flashPhase = .done("已刷入\(m.name)的\(stage.title)")
        return true
    }

    /// 第 2 阶段：刷救砖入口测试版 → 等用户拔线、按住 Esc 插上 → 看到刷机设备就算通过 → 刷回原厂
    func testRescueEntry(_ m: ExperimentalModel) async {
        guard await flashExperimental(m, stage: .rescue) else { return }
        escWaitCancelled = false
        flashPhase = .waitingEsc
        let end = Date.now.addingTimeInterval(180)
        var entered = false
        while Date.now < end, !escWaitCancelled {
            if !isConnected, FirmwareFlasher.bootDeviceList(pids: [m.bootPID]).count == 1 { entered = true; break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard entered else {
            flashPhase = escWaitCancelled ? .idle : .failed("3 分钟内没看到刷机设备。救砖入口测试版还在键盘里（能正常用）；可以再试一次，或者在第 1 阶段刷回原厂固件。")
            if !escWaitCancelled {
                CommunityTests.update(m.devID) { $0.problems.append("\(Date.now.formatted(.iso8601)) 救砖入口：按住 Esc 插线 3 分钟内没进刷机模式") }
            }
            return
        }
        CommunityTests.update(m.devID) { $0.rescueEntered = .now }
        flashPhase = .idle
        await flashExperimental(m, stage: .stock, rescue: true)
    }

    func cancelEscWait() { escWaitCancelled = true }

    /// 第 3 阶段：刷增强固件 → 读扫键计数算实际扫描率
    func testFullFirmware(_ m: ExperimentalModel) async {
        guard await flashExperimental(m, stage: .full) else { return }
        try? await Task.sleep(for: .seconds(1))
        guard let a = await readScanCount() else { return }
        let t0 = ProcessInfo.processInfo.systemUptime
        try? await Task.sleep(for: .seconds(2))
        guard let b = await readScanCount() else { return }
        let hz = Double(b &- a) / (ProcessInfo.processInfo.systemUptime - t0)
        CommunityTests.update(m.devID) { $0.scanHz = hz }
        flashPhase = .done(String(format: "已刷入%@的增强固件，实测扫描率 %.0f Hz", m.name, hz))
    }

    private func flashStep(_ step: FirmwareFlasher.Step) {
        log.notice("flash step \(String(describing: step), privacy: .public)")
        switch flashPhase {
        case .enteringBoot, .waitingBoot, .writing, .finishing: break
        default: return          // 进度回调是异步送过来的，已经进入下一阶段就不要倒回去
        }
        switch step {
        case .enteringBoot: flashPhase = .enteringBoot
        case .waitingBoot: flashPhase = .waitingBoot
        case let .writing(sent, total): flashPhase = .writing(sent: sent, total: total)
        case .finishing: flashPhase = .finishing
        }
    }

    /// 等键盘到某个状态。等的时候如果读取失败了（刚刷完机、刚重连的键盘还在整理配置，会丢命令），
    /// 每 3 秒重新读一次，不能干等到超时就当刷机失败
    private func waitUntil(seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        var lastRetry = Date.now
        while Date.now < end {
            if cond() { return true }
            if case .failed = status, device != nil, Date.now.timeIntervalSince(lastRetry) >= 3 {
                lastRetry = .now
                await reloadAll()
                continue
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return cond()
    }

    /// 有线插上后第一次读取：失败了隔一会儿再试两次（键盘刚上电、刚切模式时偶尔不回第一条命令）
    private func initialLoad() async {
        let gen = connection
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1.5)) }
            guard gen == connection else { return }
            await reloadAll()
            guard case .failed = status else { return }
        }
    }

    /// 刷机前自动备份放在这里（~/Library 在文件选择框里默认是隐藏的，所以要有个按钮直接打开）
    static var flashBackupDirectory: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("RoyalKey/刷机前备份", isDirectory: true)
    }

    static func revealFlashBackups() {
        guard let dir = flashBackupDirectory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func saveFlashBackup(_ b: KeyboardBackup) throws -> URL {
        guard let dir = Self.flashBackupDirectory else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "\(colorway.shortName) \(f.string(from: .now)).json"
        let url = dir.appendingPathComponent(name)
        try b.encoded().write(to: url, options: .atomic)
        return url
    }
}
