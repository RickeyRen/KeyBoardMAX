import AppKit

// WindowServer 的私有接口：远程桌面、屏幕共享类 App 用它在自己窗口在前台时
// 暂停系统快捷键（F11 显示桌面、调度中心、Cmd-Tab 等），不需要任何权限。
private typealias CGSConnectionID = Int32
@_silgen_name("CGSMainConnectionID") private func CGSMainConnectionID() -> CGSConnectionID
@_silgen_name("CGSSetGlobalHotKeyOperatingMode")
private func CGSSetGlobalHotKeyOperatingMode(_ cid: CGSConnectionID, _ mode: Int32) -> Int32

/// 按键测试时暂停系统快捷键，按 F11 之类的键不会真的触发系统功能。
/// 只在驱动窗口处于前台时生效：切到别的 App、离开按键测试页或退出驱动都会恢复。
@MainActor
final class SystemHotKeyBlocker {
    static let shared = SystemHotKeyBlocker()

    private enum Mode: Int32 { case enable = 0, disable = 1 }
    private var wanted = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SystemHotKeyBlocker.shared.apply() }
            })
        }
        observers.append(nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SystemHotKeyBlocker.shared.setBlocking(false) }
        })
    }

    /// 按键测试页出现时 true，消失时 false
    func setBlocking(_ on: Bool) {
        wanted = on
        apply()
    }

    private func apply() {
        let block = wanted && NSApp.isActive
        _ = CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), (block ? Mode.disable : .enable).rawValue)
    }
}
