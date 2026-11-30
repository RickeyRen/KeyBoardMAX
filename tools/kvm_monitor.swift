// 测量 KVM 切回这台 Mac 后，键盘多久能用。
// 用法：swift tools/kvm_monitor.swift   （Ctrl-C 结束）
// 打印每个 USB 设备 / 键盘 HID 接口出现、消失的时间，以及切回后第一次收到按键的时间。
// 测法：切回之前就开始反复轻点 Shift，第一次收到按键的时间就是“键盘可用”的时间。
import Foundation
import IOKit
import IOKit.hid
import IOKit.usb

let t0 = Date()
var lastAttach: Date?
var waitingKey = false
func ms(_ d: Date) -> String { String(format: "%8.0f ms", d.timeIntervalSince(t0) * 1000) }
func since(_ d: Date?) -> String { d.map { String(format: " (+%.0f ms 距第一个 USB 设备出现)", Date().timeIntervalSince($0) * 1000) } ?? "" }
func log(_ s: String) { print("\(ms(Date()))  \(s)"); fflush(stdout) }

func prop(_ s: io_service_t, _ k: String) -> Any? {
    IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

// USB 设备出现 / 消失
let port = IONotificationPortCreate(kIOMainPortDefault)!
CFRunLoopAddSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)

func usbCallback(added: Bool) -> IOServiceMatchingCallback {
    added ? { _, it in
        while case let s = IOIteratorNext(it), s != 0 {
            let name = (prop(s, "USB Product Name") as? String) ?? "?"
            let loc = (prop(s, "locationID") as? Int).map { String(format: "%08x", $0) } ?? "?"
            if lastAttach == nil || Date().timeIntervalSince(lastAttach!) > 5 { lastAttach = Date(); print("—— 新一轮连接 ——") }
            log("USB 接入  \(name) @\(loc)\(since(lastAttach))")
            IOObjectRelease(s)
        }
    } : { _, it in
        while case let s = IOIteratorNext(it), s != 0 {
            let name = (prop(s, "USB Product Name") as? String) ?? "?"
            log("USB 断开  \(name)")
            IOObjectRelease(s)
        }
    }
}

var itAdd: io_iterator_t = 0, itDel: io_iterator_t = 0
IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"), usbCallback(added: true), nil, &itAdd)
IOServiceAddMatchingNotification(port, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"), usbCallback(added: false), nil, &itDel)
// 先把已有的设备清空，不打印
while case let s = IOIteratorNext(itAdd), s != 0 { IOObjectRelease(s) }
while case let s = IOIteratorNext(itDel), s != 0 { IOObjectRelease(s) }

// 键盘 HID 接口 + 按键
let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0x3151] as CFDictionary)
IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, dev in
    let up = IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
    let u = IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
    log(String(format: "HID 就绪  usagePage 0x%X usage %d", up, u) + since(lastAttach))
    if up == 1 && u == 6 { waitingKey = true }
}, nil)
IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, _ in log("HID 移除") }, nil)
IOHIDManagerRegisterInputValueCallback(mgr, { _, _, _, v in
    let e = IOHIDValueGetElement(v)
    guard IOHIDElementGetUsagePage(e) == 7, waitingKey else { return }
    waitingKey = false
    log("第一次收到按键" + since(lastAttach))
}, nil)
IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
log(r == kIOReturnSuccess ? "开始监测（按键监听已开启）" : String(format: "开始监测（打开 HID 失败 0x%x，可能没有输入监控权限，只记录设备出现时间）", r))
CFRunLoopRun()
