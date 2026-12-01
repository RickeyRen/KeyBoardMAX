import Foundation
import IOKit.hid
import os

private let hidLog = Logger(subsystem: "com.renjiawei.royalkey", category: "hid")

/// 直接读御斧键盘自己发出的 HID 按键报告。
///
/// 和 App 内 NSEvent 监听相比：
/// - 系统快捷键（F11 显示桌面、调度中心等）在系统层就被拿走了，App 收不到 NSEvent，但 HID 报告照样能读到；
/// - Num Lock 在 Mac 上被映射成小键盘 Clear，有的系统设置下不产生按键事件，读 HID 不受影响；
/// - 只统计这把键盘，不会把笔记本自带键盘的按键算进来；窗口不在前台也能读。
/// 需要“输入监控”权限（macOS 对读取键盘输入的要求）。
@MainActor
final class HIDKeyListener {
    enum Access { case granted, denied, unknown }

    /// usage page 0x07 的按键：(HID 键码, 是否按下)
    var onKey: ((UInt8, Bool) -> Void)?
    /// 多媒体键（usage page 0x0C）按下：说明按的是 Fn 组合键
    var onConsumer: ((UInt32) -> Void)?

    private var manager: IOHIDManager?

    static var access: Access {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: .granted
        case kIOHIDAccessTypeDenied: .denied
        default: .unknown
        }
    }

    /// 第一次调用会弹出系统授权框；返回是否已授权
    @discardableResult
    static func requestAccess() -> Bool { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let dicts = HIDMonitor.matches.map { [kIOHIDVendorIDKey: $0.vid, kIOHIDProductIDKey: $0.pid] as [String: Any] }
        IOHIDManagerSetDeviceMatchingMultiple(m, dicts as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            let el = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(el), usage = IOHIDElementGetUsage(el)
            let v = IOHIDValueGetIntegerValue(value)
            let me = Unmanaged<HIDKeyListener>.fromOpaque(ctx!).takeUnretainedValue()
            hidLog.debug("value page=0x\(String(page, radix: 16), privacy: .public) usage=0x\(String(usage, radix: 16), privacy: .public) v=\(v, privacy: .public)")
            MainActor.assumeIsolated {
                switch page {
                case UInt32(kHIDPage_KeyboardOrKeypad):
                    // 0x00–0x03 是“无键 / 翻滚错误”等占位值
                    guard (0x04...0xE7).contains(usage) else { return }
                    me.onKey?(UInt8(usage), v != 0)
                case UInt32(kHIDPage_Consumer):
                    if v != 0, usage != 0 { me.onConsumer?(usage) }
                default: break
                }
            }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
    }

    func stop() {
        guard let m = manager else { return }
        IOHIDManagerRegisterInputValueCallback(m, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
    }
}
