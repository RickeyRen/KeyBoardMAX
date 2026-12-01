import Foundation
import IOKit.hid

/// 监听键盘配置接口的插拔。
@MainActor
final class HIDMonitor {
    /// 有线 Y98：老版（yc400，0x4007）和 SoC 版（yc500，Y98/D98 都是 0x4015）。
    /// 旧款主板的 2.4G 接收器 0x25A7:0x2422：原厂驱动里它不是“通用接收器（dongle_common）”，
    /// 配置接口和有线一样（接口 2、UsagePage 0xFFFF、Usage 2），命令原样转发给键盘。
    /// （0x25A7:0x2420 是 Akko 等别家键盘的接收器，不是我们的。）
    static let receiver = (vid: 0x25A7, pid: 0x2422)
    static let matches: [(vid: Int, pid: Int)] = [(0x3151, 0x4007), (0x3151, 0x4015), receiver]

    static func isReceiver(_ dev: IOHIDDevice) -> Bool {
        (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) == receiver.vid &&
            (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) == receiver.pid
    }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    var onAttach: ((IOHIDDevice) -> Void)?
    var onRemove: ((IOHIDDevice) -> Void)?

    func start() {
        let dicts = Self.matches.map { m -> [String: Any] in
            [
                kIOHIDVendorIDKey: m.vid,
                kIOHIDProductIDKey: m.pid,
                kIOHIDPrimaryUsagePageKey: 0xFFFF,
                kIOHIDPrimaryUsageKey: 2,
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
