import AppKit
import SwiftUI

/// “输入监控”授权引导，和 RemoteMAX 加速服务的权限引导同一套做法：
/// 独立窗口，欢迎 → 输入监控 → 完成 三步，顶部步骤条；权限页左边讲清楚为什么要、开了能做什么，
/// 右边一张「系统设置」示意卡片，光标动画演示该点哪个开关；点「打开系统设置」后屏幕右下角浮出小助手，
/// 图标可以直接拖进权限列表（列表里没有时用）。每 0.8 秒刷新状态，开好了自动打勾进入完成页。
/// 系统说授权了但还读不到（进程要重开）时给「重新打开驱动」，重开后自动回到引导里接着走。
///
/// 什么时候弹：只在用户点“开启…”“修复…”时（这个权限是可选的），以及为了它重开驱动之后。
/// 授权只由用户自己在系统设置里点。
enum GuideStep: Int, CaseIterable {
    case welcome, permission, done
    var label: String {
        switch self {
        case .welcome: "欢迎"
        case .permission: "输入监控"
        case .done: "完成"
        }
    }
}

enum Brand {
    static let accent = Color(red: 0.04, green: 0.52, blue: 1.0)      // #0A84FF
    static let accent2 = Color(red: 0.39, green: 0.82, blue: 1.0)     // #64D2FF
    static let gradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let good = Color(red: 0.19, green: 0.78, blue: 0.35)
    static let goodGradient = LinearGradient(colors: [Color(red: 0.2, green: 0.84, blue: 0.4), Color(red: 0.1, green: 0.66, blue: 0.5)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)
    @MainActor static var appIcon: NSImage { NSApp.applicationIconImage }
    static var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "KeyBoardMAX" }
}

@MainActor @Observable
final class GuideState {
    var step: GuideStep = .welcome
    /// 点过“打开系统设置”：显示“等你打开开关”和过一会儿的排错提示
    var asked = false
    /// 等了一阵还没生效：提示删掉重加
    var slow = false
    /// 截图测试：-debugGuideFake granted|blocked|denied 固定权限状态，不碰系统
    let fake = UserDefaults.standard.string(forKey: "debugGuideFake")

    var usable: Bool { fake.map { $0 == "granted" } ?? InputMonitoring.shared.usable }
    var blocked: Bool { fake.map { $0 == "blocked" } ?? InputMonitoring.shared.blocked }
    var relaunched: Bool { InputMonitoring.shared.relaunchedForPermission }
}

@MainActor
final class PermissionGuide: NSObject, NSWindowDelegate {
    static let shared = PermissionGuide()
    let state = GuideState()
    private var window: NSWindow?
    private var helper: NSPanel?
    private var timer: Timer?
    private var advancing = false
    private var askedAt: Date?

    /// 打开引导：已经能用就直接是完成页；系统说授权了但读不到就直接到权限页（显示重开）
    func show() {
        InputMonitoring.shared.refresh()
        state.asked = state.asked || state.relaunched
        let step: GuideStep = state.usable ? .done : (state.blocked || state.relaunched) ? .permission : .welcome
        state.step = step
        let w = window ?? makeWindow()
        window = w
        startTimer()
        if !w.isVisible { w.center() }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: GuideView.size),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []   // 别让 SwiftUI 按内容把窗口撑高（标题栏那 28 点）
        w.contentView = host
        w.setFrame(NSRect(origin: .zero, size: GuideView.size), display: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = "开启输入监控"
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        return w
    }

    private var view: GuideView {
        GuideView(state: state, actions: .init(
            go: { [weak self] in self?.go($0) },
            openSettings: { [weak self] in self?.openSettings() },
            relaunch: { InputMonitoring.shared.relaunch() },
            openKeyTest: { [weak self] in
                InputMonitoring.shared.requestedPage = .keyTest
                self?.window?.close()
            },
            close: { [weak self] in self?.window?.close() }))
    }

    private func go(_ step: GuideStep) {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { state.step = step }
        if step != .permission { hideHelper() }
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let before = (state.usable, state.blocked)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { InputMonitoring.shared.refresh() }
        if let t = askedAt, !state.slow, Date().timeIntervalSince(t) > 25 { withAnimation { state.slow = true } }
        guard before != (state.usable, state.blocked) else { return }
        // 刚开好：停一下让用户看到打勾，再自动进完成页，并把用户带回引导窗口
        guard state.step == .permission, state.usable, !advancing else { return }
        advancing = true
        hideHelper()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self else { return }
            self.advancing = false
            self.go(.done)
            self.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { timer?.invalidate(); timer = nil; hideHelper() }
    }

    private func openSettings() {
        // 第一次：弹系统授权框，顺带把驱动登记进列表（开关是关的）；之后直接开设置页
        if !state.asked, InputMonitoring.shared.access == .unknown { InputMonitoring.shared.requestSystemPrompt() }
        state.asked = true
        askedAt = askedAt ?? .now
        InputMonitoring.shared.openSystemSettings()
        showHelper()
    }

    // MARK: 小助手（系统设置旁边的浮动提示）

    private func showHelper() {
        let size = HelperView.size
        let panel = helper ?? {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .floating
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: HelperView(close: { [weak self] in self?.hideHelper() }))
            return p
        }()
        helper = panel
        if let vf = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.maxX - size.width - 24, y: vf.minY + 24))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = 1 }
    }

    private func hideHelper() {
        guard let panel = helper, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 },
                                            completionHandler: { panel.orderOut(nil) })
    }

    /// 截图测试：不上屏，离屏画到 PNG。
    /// `KeyBoardMAX --render-guide 输出.png [welcome|permission|done|helper] [light|dark]`，权限状态用 -debugGuideFake
    static func renderPNG(to path: String, which: String, appearance: String?) {
        let g = PermissionGuide.shared
        let root: AnyView
        let size: CGSize
        if which == "helper" {
            root = AnyView(HelperView(close: {}).padding(30).background(Color.gray.opacity(0.35)))
            size = CGSize(width: HelperView.size.width + 60, height: HelperView.size.height + 60)
        } else {
            g.state.step = GuideStep.allCases.first { "\($0)" == which } ?? .welcome
            g.state.asked = UserDefaults.standard.bool(forKey: "debugGuideAsked")
            g.state.slow = UserDefaults.standard.bool(forKey: "debugGuideSlow")
            root = AnyView(g.view)
            size = GuideView.size
        }
        let host = NSHostingView(rootView: root)
        if let a = appearance { host.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua) }
        host.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

// MARK: - 主窗口

struct GuideActions {
    let go: (GuideStep) -> Void
    let openSettings: () -> Void
    let relaunch: () -> Void
    let openKeyTest: () -> Void
    let close: () -> Void
}

struct GuideView: View {
    static let size = CGSize(width: 720, height: 560)
    @Bindable var state: GuideState
    let actions: GuideActions

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            // 顶部一团品牌色光晕
            RadialGradient(colors: [Brand.accent.opacity(0.22), Brand.accent2.opacity(0.08), .clear],
                           center: UnitPoint(x: 0.5, y: -0.15), startRadius: 10, endRadius: 520)
            VStack(spacing: 0) {
                StepIndicator(state: state)
                    .padding(.top, 18)
                ZStack {
                    switch state.step {
                    case .welcome: WelcomePage().transition(.pageSlide)
                    case .permission: PermissionPage(state: state, actions: actions).transition(.pageSlide)
                    case .done: DonePage().transition(.pageSlide)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 44)
                Footer(state: state, actions: actions)
                    .padding(.horizontal, 28).padding(.bottom, 22)
            }
        }
        // 铺满窗口：系统可能把标题栏高度算进窗口（macOS 27 实测窗口比设计高 32 点），固定高度会在底部留一截空白
        .frame(minWidth: Self.size.width, maxWidth: .infinity, minHeight: Self.size.height, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

extension AnyTransition {
    static var pageSlide: AnyTransition {
        .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity))
    }
}

/// 顶部步骤条：欢迎 — 输入监控 — 完成
private struct StepIndicator: View {
    let state: GuideState

    var body: some View {
        HStack(spacing: 8) {
            ForEach(GuideStep.allCases, id: \.self) { s in
                HStack(spacing: 6) {
                    ZStack {
                        Circle().fill(fill(s)).frame(width: 18, height: 18)
                        if finished(s) {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.white)
                        } else {
                            Text("\(s.rawValue + 1)").font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(s == state.step ? .white : .secondary)
                        }
                    }
                    Text(s.label).font(.system(size: 12, weight: s == state.step ? .semibold : .regular))
                        .foregroundStyle(s == state.step ? .primary : .secondary)
                }
                if s != .done {
                    Capsule().fill(finished(s) ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.secondary.opacity(0.2)))
                        .frame(width: 28, height: 2)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06)))
    }

    private func finished(_ s: GuideStep) -> Bool {
        switch s {
        case .welcome: state.step != .welcome
        case .permission: state.usable
        case .done: state.step == .done
        }
    }

    private func fill(_ s: GuideStep) -> AnyShapeStyle {
        if finished(s) { return s == .welcome ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Brand.goodGradient) }
        if s == state.step { return AnyShapeStyle(Brand.gradient) }
        return AnyShapeStyle(Color.secondary.opacity(0.18))
    }
}

// MARK: 欢迎

private struct WelcomePage: View {
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            HeroIllustration()
            VStack(spacing: 8) {
                Text("让 \(Brand.appName) 听见每一个键")
                    .font(.system(size: 26, weight: .bold))
                Text("灯光、改键、设置和刷机都不需要额外权限。\n想在按键测试里测到 Fn、F11，或者实测回报率，再开一项系统权限，大约 20 秒。")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineSpacing(3)
            }
            HStack(spacing: 10) {
                FeatureChip(symbol: "fn", text: "测到 Fn / F11")
                FeatureChip(symbol: "waveform.path.ecg", text: "实测回报率")
                FeatureChip(symbol: "lock.shield.fill", text: "只读这把键盘")
            }
            Spacer(minLength: 0)
        }
    }
}

private struct FeatureChip: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.gradient)
            Text(text).font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07)))
    }
}

/// 键盘 ··•·· 驱动图标 ··•·· Mac，中间的点一直往前流
private struct HeroIllustration: View {
    var body: some View {
        HStack(spacing: 14) {
            DeviceGlyph(symbol: "keyboard", size: 58)
            FlowDots().frame(width: 90)
            Image(nsImage: Brand.appIcon)
                .resizable().interpolation(.high)
                .frame(width: 112, height: 112)
                .shadow(color: Brand.accent.opacity(0.35), radius: 24, y: 10)
            FlowDots().frame(width: 90)
            DeviceGlyph(symbol: "laptopcomputer", size: 64)
        }
        .frame(height: 130)
    }
}

private struct DeviceGlyph: View {
    let symbol: String
    let size: CGFloat
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .thin))
            .foregroundStyle(LinearGradient(colors: [.primary.opacity(0.85), .primary.opacity(0.45)], startPoint: .top, endPoint: .bottom))
            .frame(width: 80)
    }
}

private struct FlowDots: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let n = 7
                for i in 0..<n {
                    let x = size.width * CGFloat(i) / CGFloat(n - 1)
                    let phase = (t * 1.4 - Double(i) / Double(n)).truncatingRemainder(dividingBy: 1)
                    let glow = max(0, 1 - abs(phase - 0.5) * 4)
                    let r = 2.2 + 1.6 * glow
                    let rect = CGRect(x: x - r, y: size.height / 2 - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(Brand.accent.opacity(0.25 + 0.75 * glow)))
                }
            }
        }
        .frame(height: 12)
    }
}

// MARK: 权限页

private struct PermissionPage: View {
    @Bindable var state: GuideState
    let actions: GuideActions

    private var granted: Bool { state.usable }

    var body: some View {
        HStack(alignment: .center, spacing: 36) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    IconTile(symbol: granted ? "checkmark" : "keyboard", granted: granted, size: 46)
                    Text("可选")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .foregroundStyle(.secondary)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                Text(granted ? "输入监控已开启" : "允许输入监控")
                    .font(.system(size: 24, weight: .bold))
                    .contentTransition(.opacity)
                Text("驱动直接读这把键盘发出的按键信号，系统快捷键占走的键也能收到。只读御斧键盘，不记录、不上传。")
                    .font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach([("fn", "按键测试测到 Fn、F11 和 Num Lock"), ("waveform.path.ecg", "性能页实测回报率和按键抖动"),
                             ("lock.shield", "灯光、改键、刷机都不受影响")], id: \.1) { b in
                        HStack(spacing: 10) {
                            Image(systemName: b.0).font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Brand.gradient).frame(width: 22)
                            Text(b.1).font(.system(size: 13))
                        }
                    }
                }
                .padding(.top, 2)
                if !granted {
                    if state.blocked {
                        RelaunchHint(stuck: state.relaunched)
                    } else if state.relaunched || state.slow {
                        StuckHint()
                    } else if state.asked {
                        WaitingHint()
                    }
                }
            }
            .frame(width: 300, alignment: .leading)

            SettingsMock(granted: granted)
        }
    }
}

private struct IconTile: View {
    let symbol: String
    let granted: Bool
    let size: CGFloat
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(granted ? AnyShapeStyle(Brand.goodGradient) : AnyShapeStyle(Brand.gradient),
                        in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .shadow(color: (granted ? Brand.good : Brand.accent).opacity(0.35), radius: 10, y: 4)
            .contentTransition(.symbolEffect(.replace))
    }
}

private struct WaitingHint: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("等你在系统设置里打开开关…").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }
}

/// 系统说授权了，但驱动还读不到按键：重开进程才生效。重开过还这样就是授权记录对不上
/// 动作在底栏的主按钮（重新打开驱动），这里只解释
private struct RelaunchHint: View {
    let stuck: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 14, weight: .semibold)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(stuck ? "重开过了还是读不到" : "开关已经打开了").font(.system(size: 12, weight: .semibold))
                Text(stuck ? "在列表里选中它点「−」删掉，把右下角的图标拖进去再打开" : "macOS 要重新打开驱动才生效，设置都不会变")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.25)))
    }
}

/// 等了一阵还没生效：多半是列表里那条记录属于别的版本（换过版本、自己编译过）
private struct StuckHint: View {
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "questionmark.circle").font(.system(size: 14, weight: .semibold)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("开关开了，这里还在等？").font(.system(size: 12, weight: .semibold))
                Text("列表里那条多半是旧版本留下的：选中它点「−」删掉，把右下角的图标拖进去再打开")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.25)))
    }
}

/// 「系统设置」示意卡片：列表里高亮的那一行就是驱动，光标移过去点开关，循环演示
private struct SettingsMock: View {
    let granted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach([Color.red, .yellow, .green], id: \.self) { c in Circle().fill(c.opacity(0.85)).frame(width: 9, height: 9) }
                Spacer().frame(width: 10)
                Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                Text("输入监控").font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            Divider().opacity(0.5)
            VStack(spacing: 0) {
                FakeRow(color: .purple, width: 70, on: true)
                Divider().padding(.leading, 44).opacity(0.5)
                TimelineView(.animation(paused: granted)) { tl in
                    OurRow(phase: granted ? 1.0 : Self.phase(tl.date), granted: granted)
                }
                Divider().padding(.leading, 44).opacity(0.5)
                FakeRow(color: .orange, width: 96, on: false)
                Divider().padding(.leading, 44).opacity(0.5)
                FakeRow(color: .teal, width: 58, on: true)
            }
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(12)
            HStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 10, weight: .bold))
                Text("│").foregroundStyle(.quaternary)
                Image(systemName: "minus").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.bottom, 12)
        }
        .frame(width: 300)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.14), radius: 24, y: 12)
    }

    /// 3.2 秒一轮：0–0.45 光标移过去，0.45–0.55 按下，开关打开，停一会儿再重来
    static func phase(_ d: Date) -> Double {
        d.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2
    }
}

private struct FakeRow: View {
    let color: Color
    let width: CGFloat
    let on: Bool
    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(color.gradient.opacity(0.55)).frame(width: 22, height: 22)
            Capsule().fill(Color.primary.opacity(0.12)).frame(width: width, height: 7)
            Spacer()
            MiniToggle(on: on, dim: true)
        }
        .padding(.horizontal, 10).frame(height: 40)
    }
}

private struct OurRow: View {
    let phase: Double
    let granted: Bool

    var body: some View {
        let on = granted || (phase > 0.5 && phase < 0.95)
        let pressed = !granted && phase > 0.45 && phase < 0.53
        // 光标从左下飘到开关上
        let t = min(1, phase / 0.45)
        let ease = t * t * (3 - 2 * t)
        HStack(spacing: 10) {
            Image(nsImage: Brand.appIcon).resizable().interpolation(.high).frame(width: 24, height: 24)
            Text(Brand.appName).font(.system(size: 12, weight: .semibold))
            Spacer()
            MiniToggle(on: on, dim: false)
                .scaleEffect(pressed ? 0.92 : 1)
                .overlay(alignment: .topLeading) {
                    if !granted {
                        Image(systemName: "cursorarrow")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(.black)
                            .shadow(color: .white, radius: 0.5).shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                            .offset(x: 14 - 70 * (1 - ease), y: 10 + 34 * (1 - ease))
                            .opacity(phase > 0.95 ? 0 : 1)
                            .scaleEffect(pressed ? 0.88 : 1)
                    }
                }
        }
        .padding(.horizontal, 10).frame(height: 44)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill((granted ? Brand.good : Brand.accent).opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(granted ? Brand.good.opacity(0.7) : Brand.accent.opacity(0.55 + 0.35 * sin(phase * .pi * 2)), lineWidth: 1.5)
        )
        .padding(.horizontal, 3)
    }
}

private struct MiniToggle: View {
    let on: Bool
    let dim: Bool
    var body: some View {
        Capsule()
            .fill(on ? (dim ? Color.secondary.opacity(0.45) : Brand.accent) : Color.secondary.opacity(0.22))
            .frame(width: 32, height: 19)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5).padding(2)
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: on)
    }
}

// MARK: 完成

private struct DonePage: View {
    @State private var pop = CommandLine.arguments.contains("--render-guide")

    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 0)
            ZStack {
                ForEach(0..<3) { i in
                    Circle().stroke(Brand.good.opacity(0.18 - Double(i) * 0.05), lineWidth: 1.5)
                        .frame(width: 96 + CGFloat(i) * 34, height: 96 + CGFloat(i) * 34)
                        .scaleEffect(pop ? 1 : 0.6).opacity(pop ? 1 : 0)
                }
                Circle().fill(Brand.goodGradient).frame(width: 88, height: 88)
                    .shadow(color: Brand.good.opacity(0.45), radius: 20, y: 8)
                Image(systemName: "checkmark").font(.system(size: 38, weight: .bold)).foregroundStyle(.white)
                    .scaleEffect(pop ? 1 : 0.3)
            }
            .frame(height: 170)
            VStack(spacing: 8) {
                Text("一切就绪").font(.system(size: 26, weight: .bold))
                Text("去按键测试页按一下 Fn 试试：现在它也会亮起来。")
                    .font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Spacer(minLength: 0)
        }
        .onAppear { withAnimation(.spring(response: 0.55, dampingFraction: 0.6).delay(0.1)) { pop = true } }
    }
}

// MARK: 底栏

private struct Footer: View {
    @Bindable var state: GuideState
    let actions: GuideActions

    var body: some View {
        HStack {
            switch state.step {
            case .welcome:
                Button("以后再说", action: actions.close).buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                PrimaryButton(title: "开始设置", symbol: "arrow.right") { actions.go(state.usable ? .done : .permission) }
            case .permission:
                Button("上一步") { actions.go(.welcome) }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if state.usable {
                    PrimaryButton(title: "继续", symbol: "arrow.right") { actions.go(.done) }
                } else if state.blocked {
                    PrimaryButton(title: "重新打开驱动", symbol: "arrow.triangle.2.circlepath", action: actions.relaunch)
                } else {
                    PrimaryButton(title: state.asked ? "再次打开系统设置" : "打开系统设置", symbol: "gearshape.fill", action: actions.openSettings)
                }
            case .done:
                Button("完成", action: actions.close).buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                PrimaryButton(title: "去按键测试", symbol: "arrow.right", action: actions.openKeyTest)
            }
        }
        .font(.system(size: 13))
    }
}

private struct PrimaryButton: View {
    let title: String
    let symbol: String?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 14, weight: .semibold))
                if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .bold)) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 22).frame(height: 38)
            .background(Brand.gradient, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.25)))
            .shadow(color: Brand.accent.opacity(hover ? 0.5 : 0.3), radius: hover ? 14 : 9, y: 4)
            .scaleEffect(hover ? 1.02 : 1)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }
}

// MARK: - 小助手

/// 系统设置开着时浮在屏幕右下角：告诉用户该打开哪个开关；列表里找不到时，把图标直接拖进去
struct HelperView: View {
    static let size = CGSize(width: 400, height: 120)
    let close: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            VStack(spacing: 4) {
                Image(nsImage: Brand.appIcon).resizable().interpolation(.high)
                    .frame(width: 52, height: 52)
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                    .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
                    .help("拖进系统设置的列表里")
                Text("可拖动").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("在「输入监控」里打开").font(.system(size: 12)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(Brand.appName).font(.system(size: 14, weight: .semibold))
                    TimelineView(.animation) { tl in
                        MiniToggle(on: SettingsMock.phase(tl.date) > 0.3, dim: false)
                    }
                }
                Text("找不到，或开了不生效？选中它点「−」删掉，再把左边的图标拖进去。")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            VStack {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 18, height: 18).background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
    }
}
