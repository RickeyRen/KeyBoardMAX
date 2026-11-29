import Foundation
import IOKit.hid

/// 监听键盘配置接口的插拔。
@MainActor
final class HIDMonitor {
    /// 有线 Y98。2.4G 接收器（0x25A7:0x2422）走另一套“接收器转发”逻辑，暂不支持。
    static let matches: [(vid: Int, pid: Int)] = [(0x3151, 0x4007)]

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
            NSLog("[RoyalKey] attach"); MainActor.assumeIsolated { me.onAttach?(device) }
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<HIDMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.onRemove?(device) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        NSLog("[RoyalKey] IOHIDManagerOpen = 0x%08X", r)
    }
}
