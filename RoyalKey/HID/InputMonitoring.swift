import AppKit
import IOKit.hid
import SwiftUI

/// “输入监控”权限，全 App 共用一份。
///
/// 驱动的主要功能（灯光、改键、设置、刷机）走配置接口，不需要这个权限；只有直接读键盘按键信号的地方要：
/// 按键测试（Fn、F11 这类被系统占用的键）、性能页的回报率实测和抖动检测。所以启动时不弹授权框，
/// 各个入口都打开同一个引导窗口（PermissionGuideView）。
///
/// 三种情况要分清：
/// - 没授权：IOHIDCheckAccess 不是 granted；
/// - 授权了也真能读：granted，并且能打开这把键盘的按键接口；
/// - 授权了却读不到（blocked）：系统说 granted，打开按键接口却被拒。常见于刚在系统设置里打开、进程还没重启。
/// 还有一种系统不告诉我们的：系统设置里开关开着，但记录的是别的签名（同一个 Bundle ID 的另一个版本），
/// IOHIDCheckAccess 照样返回没授权。引导窗口等一会儿还没生效时会提示删掉重加。
@MainActor
@Observable
final class InputMonitoring {
    static let shared = InputMonitoring()

    private(set) var access: HIDKeyListener.Access = HIDKeyListener.access
    /// 系统说授权了，但打开键盘按键接口被拒（要重开驱动，或者授权记录对不上）
    private(set) var blocked = false
    /// 真的能读到按键信号
    var usable: Bool { access == .granted && !blocked }
    var granted: Bool { access == .granted }

    /// 引导窗口是否打开（概览、按键测试、性能、设置的按钮都只改这个）
    var showGuide = false
    /// 为了让权限生效刚重开过驱动：启动后打开引导窗口报告结果
    private(set) var relaunchedForPermission = false

    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var poll: Timer?
    private static let relaunchKey = "relaunchedForInputMonitoring"

    private init() {
        relaunchedForPermission = UserDefaults.standard.bool(forKey: Self.relaunchKey)
        UserDefaults.standard.removeObject(forKey: Self.relaunchKey)
        refresh()
        // 调试：-debugPermissionGuide YES 启动就打开引导窗口（截图核对用，不用连键盘）
        if relaunchedForPermission || UserDefaults.standard.bool(forKey: "debugPermissionGuide") { showGuide = true }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InputMonitoring.shared.refresh() }
        }
    }

    func refresh() {
        access = HIDKeyListener.access
        blocked = access == .granted && Self.probe() == false
    }

    /// 引导窗口开着时每秒查一次：授权一生效就能立刻打勾，不用用户点“我已打开”
    func startPolling() {
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { InputMonitoring.shared.refresh() }
        }
    }

    func stopPolling() {
        poll?.invalidate()
        poll = nil
    }

    /// 没问过时弹系统授权框（同时把驱动加进系统设置的列表里，开关是关的）
    func requestSystemPrompt() {
        HIDKeyListener.requestAccess()
        refresh()
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

    func openSystemSettings() {
        NSWorkspace.shared.open(Self.settingsURL)
    }

    /// 系统设置里刚打开权限时，有时要重新打开程序才读得到按键。重开后引导窗口会自己弹出来报告结果
    func relaunch() {
        UserDefaults.standard.set(true, forKey: Self.relaunchKey)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// 试着打开键盘的按键接口（UsagePage 1 / Usage 6）：没权限时系统返回 kIOReturnNotPermitted。
    /// 没插着键盘时判断不了，返回 nil
    static func probe() -> Bool? {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let vids = Set(HIDMonitor.matches.map(\.vid))
        let dicts = vids.map { [kIOHIDVendorIDKey: $0, kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6] as [String: Any] }
        IOHIDManagerSetDeviceMatchingMultiple(m, dicts as CFArray)
        guard let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>, let dev = devices.first else { return nil }
        let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        if r == kIOReturnSuccess { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }
        return r != kIOReturnNotPermitted
    }
}

/// 各页面上开启权限的按钮：都打开同一个引导窗口
struct InputMonitoringButton: View {
    var title = "开启…"
    var prominent = false

    var body: some View {
        if prominent {
            Button(title) { InputMonitoring.shared.showGuide = true }.buttonStyle(.borderedProminent)
        } else {
            Button(title) { InputMonitoring.shared.showGuide = true }
        }
    }
}
