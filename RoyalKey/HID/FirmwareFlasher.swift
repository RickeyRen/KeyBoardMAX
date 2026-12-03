import Foundation
import IOKit.hid

/// 往键盘的引导程序写固件（协议照原厂驱动 YZWCommon.upgrade，和 tools/flash.py、flash_soc.py 一样，两种主板通用）：
/// 1. 正常模式的配置接口发 7F 55 AA 55 AA …，键盘重启成刷机设备（旧款 0x4001、SoC 0x4016）；
/// 2. 刷机设备：开始包 BA C0 + 包数 + 长度 → 每 10 ms 一包 64 字节数据 → 结束包 BA C2 + 包数 + 字节和 + 长度；
/// 3. 键盘校验通过后自己重启回正常模式。
///
/// 全部是阻塞调用，放在后台线程跑。
enum FirmwareFlasher {
    enum Step: Equatable, Sendable {
        case enteringBoot
        case waitingBoot
        case writing(sent: Int, total: Int)
        case finishing
    }

    enum Failure: LocalizedError {
        case bootNotFound
        case multipleBootDevices
        case openFailed(IOReturn)
        case startRejected
        case writeFailed(packet: Int, IOReturn)

        var errorDescription: String? {
            switch self {
            case .bootNotFound: "50 秒内没等到键盘进入刷机模式"
            case .multipleBootDevices: "同时插着不止一个刷机模式的设备，分不清该刷哪一个。请只留要刷的这把键盘"
            case let .openFailed(r): String(format: "打不开刷机设备（0x%08X）", r)
            case .startRejected: "键盘的引导程序没有回应开始命令"
            case let .writeFailed(p, r): String(format: "第 %d 包写入失败（0x%08X）", p, r)
            }
        }
    }

    static let vendorIDs = [0x3151, 0x0461]

    /// 当前插着的刷机设备（优先厂商页 0xFF01 / 1，和原厂驱动一样）
    static func bootDevices(pids: [Int]) -> [IOHIDDevice] {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let dicts = vendorIDs.flatMap { v in pids.map { [kIOHIDVendorIDKey: v, kIOHIDProductIDKey: $0] as [String: Any] } }
        IOHIDManagerSetDeviceMatchingMultiple(m, dicts as CFArray)
        guard let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else { return [] }
        func prop(_ d: IOHIDDevice, _ k: String) -> Int { IOHIDDeviceGetProperty(d, k as CFString) as? Int ?? 0 }
        return set.sorted { a, b in
            let pa = prop(a, kIOHIDPrimaryUsagePageKey) == 0xFF01 && prop(a, kIOHIDPrimaryUsageKey) == 1
            let pb = prop(b, kIOHIDPrimaryUsagePageKey) == 0xFF01 && prop(b, kIOHIDPrimaryUsageKey) == 1
            return pa && !pb
        }
    }

    static func productID(_ d: IOHIDDevice) -> Int { IOHIDDeviceGetProperty(d, kIOHIDProductIDKey as CFString) as? Int ?? 0 }

    /// 插着的刷机设备，一台键盘一条（同一台的多个接口按 USB 位置合并）
    struct BootDevice: Equatable, Sendable {
        let productID: Int
        let vendorID: Int
        let name: String
        let location: Int
    }

    static func bootDeviceList(pids: [Int]) -> [BootDevice] {
        var seen = Set<Int>()
        return bootDevices(pids: pids).compactMap { d in
            let loc = IOHIDDeviceGetProperty(d, kIOHIDLocationIDKey as CFString) as? Int ?? 0
            guard seen.insert(loc).inserted else { return nil }
            return BootDevice(productID: productID(d),
                              vendorID: IOHIDDeviceGetProperty(d, kIOHIDVendorIDKey as CFString) as? Int ?? 0,
                              name: IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String ?? "",
                              location: loc)
        }
    }

    /// 刷机。`enterBoot` 为 nil 表示键盘已经在刷机模式（救砖）。
    static func flash(_ image: FirmwareImage, bootPID: Int, enterBoot: ((_ packet: [UInt8]) throws -> Void)?,
                      progress: @Sendable (Step) -> Void) throws -> [UInt8] {
        let plan = image.otaPlan
        if let enterBoot, bootDevices(pids: [bootPID]).isEmpty {
            progress(.enteringBoot)
            try? enterBoot(plan.enterBoot)      // 键盘收到后马上重启，发送本身报错也不要紧，下面等刷机设备出现为准
            sleep(ms: 1000)
        }
        progress(.waitingBoot)
        var dev: IOHIDDevice?
        for _ in 0..<100 {
            if let d = bootDevices(pids: [bootPID]).first { dev = d; break }
            sleep(ms: 500)
        }
        guard let dev else { throw Failure.bootNotFound }
        guard bootDeviceList(pids: [bootPID]).count == 1 else { throw Failure.multipleBootDevices }
        sleep(ms: 1000)
        let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard r == kIOReturnSuccess else { throw Failure.openFailed(r) }
        defer { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }

        // 开始包：引导程序准备好后才会应答，最多试 10 次
        var started = false
        for _ in 0..<10 {
            if set(dev, plan.start) == kIOReturnSuccess {
                sleep(ms: 5)
                if let resp = get(dev), !resp.isEmpty { started = true; break }
            }
            sleep(ms: 1000)
        }
        guard started else { throw Failure.startRejected }
        sleep(ms: 1000)

        let total = plan.data.count
        for (i, pkt) in plan.data.enumerated() {
            sleep(ms: 10)
            var res = set(dev, pkt)
            if res != kIOReturnSuccess {          // 偶发失败重发一次
                sleep(ms: 50)
                res = set(dev, pkt)
            }
            guard res == kIOReturnSuccess else { throw Failure.writeFailed(packet: i, res) }
            if i % 20 == 0 || i == total - 1 { progress(.writing(sent: i + 1, total: total)) }
        }

        progress(.finishing)
        sleep(ms: 10)
        _ = set(dev, plan.end)
        sleep(ms: 5)
        // 实测成功时应答是 AB C2 45 0D 55 …。这里只记下来，不据此判断成败：
        // 真正的确认是键盘重启后用 0x3A 读到的增强固件版本号
        return get(dev) ?? []
    }

    private static func set(_ d: IOHIDDevice, _ p: [UInt8]) -> IOReturn {
        p.withUnsafeBufferPointer { IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, 0, $0.baseAddress!, $0.count) }
    }

    private static func get(_ d: IOHIDDevice) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: 64)
        var len = CFIndex(buf.count)
        let r = buf.withUnsafeMutableBufferPointer { IOHIDDeviceGetReport(d, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len) }
        return r == kIOReturnSuccess ? Array(buf.prefix(len)) : nil
    }

    private static func sleep(ms: Int) { usleep(useconds_t(ms * 1000)) }
}
