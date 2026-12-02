import Foundation
import IOKit.hid

/// 监听键盘配置接口的插拔。
@MainActor
final class HIDMonitor {
    struct Match { let vid: Int; let pid: Int; let page: Int; let usage: Int }

    /// 有线 Y98：老版（yc400，0x4007）和 SoC 版（yc500，Y98/D98 都是 0x4015），配置接口 UsagePage 0xFFFF / Usage 2。
    /// 旧款主板的 2.4G 接收器：
    /// - 0x25A7:0x2422（原厂前端配置里 Y98 / D98 用的）：配置接口和有线一样，命令原样转给键盘。还没有真机验证过。
    /// - 0x25A7:0x2420（2026-12-01 实测黑色 D98 配的是它）：没有 0xFFFF/2 接口，接口 0（键盘，UsagePage 1 / Usage 6）
    ///   带一个 64 字节无报告 ID 的 Feature 报告，原厂 iot_driver 设备表里也有这一条（Akko 等别家用）。
    ///   命令照样写 64 字节；读的时候要读 128 字节，应答在后 64 字节（前 64 字节全 0），约 125 ms 后到（KeyboardDevice.splitReply）。
    static let receivers = [Match(vid: 0x25A7, pid: 0x2420, page: 0x01, usage: 0x06),
                            Match(vid: 0x25A7, pid: 0x2422, page: 0xFFFF, usage: 2)]
    static let matches: [Match] = [Match(vid: 0x3151, pid: 0x4007, page: 0xFFFF, usage: 2),
                                   Match(vid: 0x3151, pid: 0x4015, page: 0xFFFF, usage: 2)] + receivers

    static func isReceiver(_ dev: IOHIDDevice) -> Bool {
        let vid = IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int
        let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int
        return receivers.contains { $0.vid == vid && $0.pid == pid }
    }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    var onAttach: ((IOHIDDevice) -> Void)?
    var onRemove: ((IOHIDDevice) -> Void)?

    /// 现在已经插着的匹配设备（有线拔掉后，回头找一直插着的接收器）。
    func currentDevices() -> [IOHIDDevice] {
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return Array(set)
    }

    func start() {
        // 只认 USB：键盘经蓝牙连 Mac 时报的也是 0x25A7:0x2420（键盘接口 1/6，没有 Feature 报告），
        // 不限传输方式会被当成 2.4G 接收器，一直发命令失败；刷机重启期间碰上它，还会挡住刷完的核对（2026-12-02 黑色 D98）
        let dicts = Self.matches.map { m -> [String: Any] in
            [
                kIOHIDTransportKey: "USB",
                kIOHIDVendorIDKey: m.vid,
                kIOHIDProductIDKey: m.pid,
                kIOHIDPrimaryUsagePageKey: m.page,
                kIOHIDPrimaryUsageKey: m.usage,
            ]
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, dicts as CFArray)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<HIDMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.onAttach?(device) }
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<HIDMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.onRemove?(device) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }
}
