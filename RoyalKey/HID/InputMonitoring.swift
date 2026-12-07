import AppKit
import IOKit.hid
import SwiftUI

/// “输入监控”权限，全 App 共用一份。
///
/// 驱动的主要功能（灯光、改键、设置、刷机）走配置接口，不需要这个权限；只有直接读键盘按键信号的地方要：
/// 按键测试（Fn、F11 这类被系统占用的键）、性能页的回报率实测和抖动检测。所以启动时不弹授权框，
/// 各个入口都打开同一个引导窗口（PermissionGuide，PermissionGuideView.swift）。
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

    /// 引导完成页点了“去按键测试”：主窗口切过去（引导是单独的窗口，拿不到 Router）
    var requestedPage: Page?
    /// 为了让权限生效刚重开过驱动：启动后打开引导窗口报告结果
    private(set) var relaunchedForPermission = false

    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var poll: Timer?
    private static let relaunchKey = "relaunchedForInputMonitoring"

    private init() {
        relaunchedForPermission = UserDefaults.standard.bool(forKey: Self.relaunchKey)
        UserDefaults.standard.removeObject(forKey: Self.relaunchKey)
        refresh()
        // 为了权限重开过（或调试 -debugPermissionGuide YES）：启动后打开引导报告结果
        if relaunchedForPermission || UserDefaults.standard.bool(forKey: "debugPermissionGuide") {
            DispatchQueue.main.async { PermissionGuide.shared.show() }
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InputMonitoring.shared.refresh() }
        }
    }

    func refresh() {
        var a = HIDKeyListener.access
        let readable = Self.probe()
        // IOHIDCheckAccess 的结果在进程里会缓存：驱动开着时用户在系统设置里删掉 / 关掉授权，这里照样说 granted。
        // 读不到按键时另起一个新进程问一次系统，才分得清“刚授权、要重开”和“授权已经被撤掉”
        if a == .granted, readable == false, let fresh = freshAccess() { a = fresh }
        access = a
        blocked = a == .granted && readable == false
    }

    @ObservationIgnored private var freshCache: (at: Date, value: HIDKeyListener.Access)?

    /// 新进程看到的授权状态（轮询时每秒都会走到这里，3 秒内复用上次结果）
    private func freshAccess() -> HIDKeyListener.Access? {
        if let c = freshCache, Date().timeIntervalSince(c.at) < 3 { return c.value }
        guard let v = Self.runHelper(Self.checkArg) else { return nil }
        freshCache = (Date(), v)
        return v
    }

    nonisolated private static let checkArg = "--input-monitoring-access"
    nonisolated private static let requestArg = "--input-monitoring-request"

    /// 驱动自己的可执行文件带特殊参数启动时只做权限检查 / 申请，不开窗口（RoyalKeyApp.init 最先调用）
    nonisolated static func handleHelperArguments() {
        let args = CommandLine.arguments
        if args.contains(checkArg) {
            print(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue)
            exit(0)
        }
        if args.contains(requestArg) {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            exit(0)
        }
    }

    private static func runHelper(_ arg: String) -> HIDKeyListener.Access? {
        guard let exe = Bundle.main.executableURL else { return nil }
        let p = Process()
        p.executableURL = exe
        p.arguments = [arg]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(10_000) }
        if p.isRunning { p.terminate(); return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        switch UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case kIOHIDAccessTypeGranted.rawValue: return .granted
        case kIOHIDAccessTypeDenied.rawValue: return .denied
        case .some: return .unknown
        case nil: return nil
        }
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
        // 本进程的 IOHIDRequestAccess 也吃缓存（撤销过授权后它直接说“已授权”，不会把驱动加回列表），交给新进程去申请；
        // 系统授权框会一直等用户回答，所以不等它结束
        if let exe = Bundle.main.executableURL {
            let p = Process()
            p.executableURL = exe
            p.arguments = [Self.requestArg]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) == nil { HIDKeyListener.requestAccess() }
        } else {
            HIDKeyListener.requestAccess()
        }
        freshCache = nil
        refresh()
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

    func openSystemSettings() {
        NSWorkspace.shared.open(Self.settingsURL)
    }

    /// 系统设置里刚打开权限时，有时要重新打开程序才读得到按键。重开后引导窗口会自己弹出来报告结果
    func relaunch() {
        // 不能直接开新实例：单实例保护会让新开的那个看到旧的还在、自己退出，结果驱动整个没了。
        // 交给一个小 shell 等本进程退出后再打开
        UserDefaults.standard.set(true, forKey: Self.relaunchKey)
        UserDefaults.standard.synchronize()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                       Bundle.main.bundlePath]
        guard (try? p.run()) != nil else {
            UserDefaults.standard.removeObject(forKey: Self.relaunchKey)
            return
        }
        NSApp.terminate(nil)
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
            Button(title) { PermissionGuide.shared.show() }.buttonStyle(.borderedProminent)
        } else {
            Button(title) { PermissionGuide.shared.show() }
        }
    }
}
