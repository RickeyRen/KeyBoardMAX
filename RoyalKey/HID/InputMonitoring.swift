import AppKit
import SwiftUI

/// “输入监控”权限的状态，全 App 共用一份。
///
/// 驱动的主要功能（灯光、改键、设置、刷机）走配置接口，不需要这个权限；只有直接读键盘按键信号的地方要：
/// 按键测试（Fn、F11 这类被系统占用的键）、性能页的回报率实测和抖动检测。所以启动时不弹授权框，
/// 而是在概览页、按键测试页、设置页说明用途，用户自己决定开不开。
/// 权限在系统设置里改，回到驱动（App 变成前台）时重新读一次。
@MainActor
@Observable
final class InputMonitoring {
    static let shared = InputMonitoring()

    private(set) var access: HIDKeyListener.Access = HIDKeyListener.access
    var granted: Bool { access == .granted }

    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InputMonitoring.shared.refresh() }
        }
    }

    func refresh() { access = HIDKeyListener.access }

    /// 没问过：弹系统授权框；拒绝过：只能到系统设置里打开
    func request() {
        if access == .denied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
        } else {
            HIDKeyListener.requestAccess()
            refresh()
        }
    }

    /// 系统设置里刚打开权限时，有时要重新打开程序才读得到按键
    static func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

/// 开启权限的按钮组：没问过时一个“开启”，拒绝过时“打开系统设置…” + “重新打开驱动”
struct InputMonitoringButtons: View {
    var prominent = false
    private var im: InputMonitoring { InputMonitoring.shared }

    var body: some View {
        HStack(spacing: 8) {
            if im.access == .denied {
                button("打开系统设置…") { im.request() }
                Button("重新打开驱动") { InputMonitoring.relaunch() }
                    .help("在系统设置里打开权限后，有时要重新打开驱动才生效")
            } else {
                button("开启") { im.request() }
            }
        }
    }

    @ViewBuilder private func button(_ title: String, action: @escaping () -> Void) -> some View {
        if prominent { Button(title, action: action).buttonStyle(.borderedProminent) }
        else { Button(title, action: action) }
    }
}
