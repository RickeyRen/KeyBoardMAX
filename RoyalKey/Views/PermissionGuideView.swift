import AppKit
import SwiftUI

/// “输入监控”授权引导：说明用途 → 带用户去系统设置（旁边浮一个提示面板）→ 每秒检查，生效就打勾自动关闭；
/// 授权了却读不到时引导重开驱动；一直不生效时教用户删掉旧记录重新添加。
struct PermissionGuideView: View {
    @Environment(\.dismiss) private var dismiss
    private var im: InputMonitoring { InputMonitoring.shared }

    enum Phase { case intro, waiting, relaunch, done, stuck }
    @State private var phase: Phase = .intro
    @State private var waitingSince = Date.now
    @State private var showStuckHint = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            Group {
                switch phase {
                case .intro: intro
                case .waiting: waiting
                case .relaunch: relaunch
                case .done: done
                case .stuck: stuck
                }
            }
            .padding(.horizontal, 32).padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        }
        .frame(width: 520)
        .animation(.snappy(duration: 0.3), value: phase)
        .onAppear {
            // 调试：-debugPermissionPhase waiting / relaunch / stuck 固定显示某一步（截图核对用，不改系统权限）
            switch UserDefaults.standard.string(forKey: "debugPermissionPhase") {
            case "waiting": phase = .waiting; showStuckHint = true; HelperPanel.shared.show(); return
            case "relaunch": phase = .relaunch; return
            case "stuck": phase = .stuck; HelperPanel.shared.show(); return
            default: break
            }
            im.refresh()
            im.startPolling()
            // 重开过还读不到：授权了才算“没生效”，根本没授权（比如被撤掉了）就从头引导
            if im.usable { phase = .done } else if im.granted { phase = im.relaunchedForPermission ? .stuck : .relaunch }
        }
        .onDisappear {
            im.stopPolling()
            HelperPanel.shared.hide()
        }
        .onChange(of: im.access) { evaluate() }
        .onChange(of: im.blocked) { evaluate() }
        .task(id: phase) {
            // 等了 25 秒还没生效：多半是系统设置里那条记录属于别的版本
            guard phase == .waiting, UserDefaults.standard.string(forKey: "debugPermissionPhase") == nil else { return }
            waitingSince = .now
            showStuckHint = false
            try? await Task.sleep(for: .seconds(25))
            if phase == .waiting { withAnimation { showStuckHint = true } }
        }
    }

    private func evaluate() {
        guard UserDefaults.standard.string(forKey: "debugPermissionPhase") == nil else { return }
        guard phase == .waiting || phase == .intro || phase == .relaunch else { return }
        if im.usable { finish() } else if im.granted { phase = .relaunch } else if phase == .relaunch { phase = .intro }
    }

    private func finish() {
        phase = .done
        HelperPanel.shared.hide()
        NSApp.activate()
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if phase == .done { dismiss() }
        }
    }

    // MARK: 顶部

    private var header: some View {
        HStack(spacing: 18) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 72, height: 72)
                Image(systemName: phase == .done ? "checkmark" : "keyboard")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(phase == .done ? Color.green : Color.accentColor))
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 3))
                    .offset(x: 6, y: 6)
                    .contentTransition(.symbolEffect(.replace))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.bold))
                Text(subtitle).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 22)
    }

    private var title: String {
        switch phase {
        case .intro: "开启“输入监控”"
        case .waiting: "在系统设置里打开开关"
        case .relaunch: "还差一步"
        case .done: "已经开启"
        case .stuck: "开关开了，但还没生效"
        }
    }

    private var subtitle: String {
        switch phase {
        case .intro: "可选权限，让按键测试和性能页完整可用"
        case .waiting: "打开后这里会自动打勾，不用回来点什么"
        case .relaunch: "系统已经同意了，重新打开驱动才能读到按键"
        case .done: "按键测试能测到 Fn、F11，性能页能实测回报率"
        case .stuck: "系统里那条记录多半属于别的版本，删掉重新加一次就好"
        }
    }

    // MARK: 各阶段

    private var intro: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                Benefit(icon: "fn", title: "按键测试测得到每个键", detail: "Fn、F11 这类被系统快捷键占用的键，以及 Num Lock")
                Benefit(icon: "waveform.path.ecg", title: "实测回报率和按键抖动", detail: "性能页直接读键盘发出的原始信号")
                Benefit(icon: "lock.shield", title: "只读这把键盘", detail: "不记录、不上传。灯光、改键、设置和刷固件都不需要这个权限")
            }
            HStack {
                Button("以后再说") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    start()
                } label: {
                    Text("开启输入监控").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
    }

    private func start() {
        if im.access == .unknown {
            // 系统授权框：顺带把驱动加进系统设置的列表（开关关着）
            im.requestSystemPrompt()
        }
        if im.usable { finish(); return }
        im.openSystemSettings()
        HelperPanel.shared.show()
        phase = .waiting
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ProgressView().controlSize(.small)
                Text("正在等待系统设置里的开关…").foregroundStyle(.secondary)
            }
            Steps(items: [
                "系统设置会打开“隐私与安全性 → 输入监控”",
                "找到 \(appName)，打开右边的开关（可能要输入密码或指纹）",
                "列表里没有它：把旁边提示面板里的图标拖进列表，或点列表下面的“+”到“应用程序”里选",
            ])
            if showStuckHint {
                Button {
                    phase = .stuck
                } label: {
                    Label("开关已经开了，这里还在等？", systemImage: "questionmark.circle")
                }
                .buttonStyle(.link)
                .transition(.opacity)
            }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("再次打开系统设置") {
                    im.openSystemSettings()
                    HelperPanel.shared.show()
                }
            }
        }
    }

    private var relaunch: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("macOS 只在程序启动时检查这项权限，已经在运行的驱动要重新打开一次才能读到按键信号。设置和键盘上的东西都不会变。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("稍后") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    im.relaunch()
                } label: {
                    Label("重新打开驱动", systemImage: "arrow.clockwise").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var done: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 34)).foregroundStyle(.green)
                .symbolEffect(.bounce, value: phase)
            Text("可以去按键测试页按一下 Fn 试试。").foregroundStyle(.secondary)
            Spacer()
            Button("好") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }

    private var stuck: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("系统设置里只显示一个 \(appName)，但授权记的是当时那个版本的签名。换过版本（比如从自己编译的换成下载的）后，开关看着开着，对现在这个却不算数。删掉重新加一次：")
                .fixedSize(horizontal: false, vertical: true)
            Steps(items: [
                "在“输入监控”列表里选中 \(appName)，点下面的“−”删掉",
                "把旁边提示面板里的图标拖进列表（或点“+”到“应用程序”里选 \(appName)）",
                "打开它的开关，然后点下面的“重新打开驱动”",
            ])
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("打开系统设置") {
                    im.openSystemSettings()
                    HelperPanel.shared.show()
                }
                Spacer()
                Button {
                    im.relaunch()
                } label: {
                    Label("重新打开驱动", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "KeyBoardMAX" }
}

private struct Benefit: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct Steps: View {
    let items: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, s in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(i + 1)")
                        .font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.accentColor))
                    Text(s).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - 系统设置旁的提示面板

/// 浮在系统设置窗口旁边的小面板：动画示意“打开开关”，并给一个能直接拖进列表的 App 图标。
/// 跟着系统设置窗口走；找不到系统设置窗口时停在屏幕右下角。不抢焦点。
@MainActor
final class HelperPanel {
    static let shared = HelperPanel()
    private var panel: NSPanel?
    private var follow: Timer?

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 196),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let host = NSHostingView(rootView: HelperPanelContent { [weak self] in self?.hide() })
            host.frame = p.contentRect(forFrameRect: p.frame)
            p.contentView = host
            panel = p
        }
        place()
        panel?.orderFrontRegardless()
        follow?.invalidate()
        follow = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { HelperPanel.shared.place() }
        }
    }

    func hide() {
        follow?.invalidate()
        follow = nil
        panel?.orderOut(nil)
    }

    /// 系统设置窗口右边有地方就贴右边，不然贴左边，再不然放屏幕右下角
    private func place() {
        guard let p = panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = p.frame.size
        var origin = NSPoint(x: screen.visibleFrame.maxX - size.width - 24, y: screen.visibleFrame.minY + 24)
        if let s = Self.settingsWindowFrame() {
            if s.maxX + 16 + size.width <= screen.visibleFrame.maxX {
                origin = NSPoint(x: s.maxX + 16, y: s.maxY - size.height - 60)
            } else if s.minX - 16 - size.width >= screen.visibleFrame.minX {
                origin = NSPoint(x: s.minX - 16 - size.width, y: s.maxY - size.height - 60)
            }
        }
        if p.frame.origin != origin { p.setFrameOrigin(origin) }
    }

    /// 系统设置窗口的位置（换成 AppKit 坐标：左下角为原点）
    private static func settingsWindowFrame() -> NSRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerName as String] as? String).map({ ["System Settings", "系统设置"].contains($0) }) == true,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width > 200 else { continue }
            let h = NSScreen.screens.first?.frame.height ?? 0
            return NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
        }
        return nil
    }
}

private struct HelperPanelContent: View {
    let close: () -> Void
    @State private var on = false
    private var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "KeyBoardMAX" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("找到它，打开开关", systemImage: "hand.point.up.left.fill")
                    .font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
            // 示意：列表里的那一行，开关自己来回拨
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 26, height: 26)
                Text(appName).font(.body.weight(.medium))
                Spacer()
                Capsule()
                    .fill(on ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 38, height: 22)
                    .overlay(alignment: on ? .trailing : .leading) {
                        Circle().fill(.white).padding(2).shadow(radius: 1, y: 0.5)
                    }
            }
            .padding(10)
            .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(on ? 0.6 : 0.2), lineWidth: 1.5))

            Divider()
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 44, height: 44)
                    .draggable(Bundle.main.bundleURL) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    }
                    .help("拖到系统设置的“输入监控”列表里")
                VStack(alignment: .leading, spacing: 2) {
                    Text("列表里没有它？").font(.callout.weight(.semibold))
                    Text("把这个图标拖进列表").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(width: 300, height: 196, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.08)))
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.1))
                withAnimation(.spring(duration: 0.45)) { on.toggle() }
            }
        }
    }
}
