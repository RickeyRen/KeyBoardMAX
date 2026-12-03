import SwiftUI
import AppKit

/// 按键测试：按下的键实时亮起，按过的键变绿，方便检查有没有坏轴、连击。
/// 有“输入监控”权限时直接读这把键盘的 HID 报告（系统快捷键占用的 F11、Num Lock 也能测到）；
/// 没有权限时退回 App 内事件监听，只在本窗口处于前台时有效。
struct KeyTestView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var pressed: Set<UInt8> = []
    @State private var tested: Set<UInt8> = []
    @State private var counts: [UInt8: Int] = [:]
    @State private var last: [(name: String, time: Date)] = []
    @State private var monitor: Any?
    @State private var listener = HIDKeyListener()
    @State private var access = HIDKeyListener.access
    /// Fn 本身不发给电脑；按下 Fn+多媒体键时键盘会发多媒体码，借此算 Fn 测过。
    /// 打了 FN 通知补丁的固件会直接报告 FN 按下 / 松开
    @State private var fnTested = 0
    @State private var fnDown = false
    @State private var fnDirect = false
    /// 全部按键测过时的庆祝动画：光波扫过键盘 + 彩纸
    @State private var celebrateStart: Date?
    @State private var celebrations = 0

    private var useHID: Bool { access == .granted }
    private func isFn(_ k: KeyboardLayout.Key) -> Bool { k.hid == 0 && k.name == "FN" }
    private var testable: [KeyboardLayout.Key] { store.layout.keys.filter { $0.hid != 0 || (useHID && isFn($0)) } }
    private func isTested(_ k: KeyboardLayout.Key) -> Bool { isFn(k) ? fnTested > 0 : tested.contains(k.hid) }
    private var allDone: Bool { !testable.isEmpty && testable.allSatisfy(isTested) }

    /// 庆祝动画时长：0–1.1 s 光波从左扫到右（键帽依次沉下去再弹起），1.25–1.45 s 全部键一起按一下
    /// 调试：-debugCelebrateSlow 4 把庆祝动画放慢 4 倍（截图核对用）
    private static let slow = max(1, UserDefaults.standard.double(forKey: "debugCelebrateSlow"))
    private static let waveTime = 1.1 * slow, thunkStart = 1.25 * slow, thunkEnd = 1.45 * slow, celebrateTime = 2.6 * slow

    /// 庆祝动画里这个键此刻是否发光下沉
    private func celebrating(_ k: KeyboardLayout.Key, at now: Date) -> Bool {
        guard let start = celebrateStart else { return false }
        let t = now.timeIntervalSince(start)
        if t >= Self.thunkStart && t < Self.thunkEnd { return true }
        guard t < Self.waveTime else { return false }
        let band = 0.14
        let front = t / Self.waveTime * (1 + band)
        let pos = (k.x + k.w / 2) / store.layout.width
        return pos <= front && pos > front - band
    }

    private func decoration(_ k: KeyboardLayout.Key, at now: Date) -> KeyDecoration {
        if celebrating(k, at: now), k.hid != 0 || isFn(k) { return KeyDecoration(highlight: .celebrate) }
        if isFn(k), useHID {
            if fnDown { return KeyDecoration(highlight: .pressed) }
            return fnTested > 0
                ? KeyDecoration(highlight: .tested, sublabel: fnTested > 1 ? "×\(fnTested)" : nil)
                : KeyDecoration()
        }
        if pressed.contains(k.hid) { return KeyDecoration(highlight: .pressed) }
        if tested.contains(k.hid) {
            let n = counts[k.hid] ?? 0
            return KeyDecoration(highlight: .tested, sublabel: n > 1 ? "×\(n)" : nil)
        }
        return KeyDecoration(dimmed: k.hid == 0)
    }

    private func celebrate() {
        let start = Date.now
        celebrateStart = start
        celebrations += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.celebrateTime) {
            if celebrateStart == start { celebrateStart = nil }
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            PreviewStage {
                // 庆祝动画期间逐帧刷新键帽状态（光波、整体按下），平时不刷
                TimelineView(.animation(minimumInterval: 1 / 30, paused: celebrateStart == nil)) { tl in
                    KeyboardDisplay(layout: store.layout) { _, k in decoration(k, at: tl.date) }
                }
            }
            .overlay {
                if let start = celebrateStart {
                    ConfettiView(start: start, duration: Self.celebrateTime)
                        .allowsHitTesting(false)
                }
            }

            HStack(alignment: .top, spacing: 18) {
                progressCard
                historyCard
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .padding(24)
        .onAppear {
            startMonitor()
            SystemHotKeyBlocker.shared.setBlocking(true)
        }
        .onDisappear {
            stopMonitor()
            SystemHotKeyBlocker.shared.setBlocking(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !useHID { refreshAccess() }
        }
        .onChange(of: allDone) { _, done in
            if done { celebrate() }
        }
        .task(id: tested.isEmpty && fnTested == 0) {
            // 调试：-debugKeyTestCelebrate YES 页面打开或点“重新开始”后 3 秒把所有键标成测过，触发庆祝动画（截图核对用）
            guard UserDefaults.standard.bool(forKey: "debugKeyTestCelebrate"), tested.isEmpty, fnTested == 0 else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            for k in testable where k.hid != 0 { tested.insert(k.hid); counts[k.hid] = 1 }
            fnTested = max(fnTested, 1)
        }
    }

    private var progressCard: some View {
        let done = testable.filter(isTested).count
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 22) {
                ProgressRing(done: done, total: testable.count, celebrations: celebrations)
                VStack(alignment: .leading, spacing: 6) {
                    Text(done == testable.count ? "全部按键都正常" : done == 0 ? "按一遍每个键" : "还剩 \(testable.count - done) 个键")
                        .font(.title2.weight(.bold))
                    Text(done == testable.count ? "每个键都响应了，没有坏轴。" : "按过的键会变绿，同一个键按了几次会标在键帽上。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if useHID {
                Text(fnDirect
                     ? "正在直接读取键盘信号，测试期间系统快捷键暂停（F11 不会显示桌面），切到别的 App 就恢复。这把键盘的固件会报告 FN 键，可以直接按。"
                     : store.isSoC
                     ? "正在直接读取键盘信号，测试期间系统快捷键暂停（F11 不会显示桌面），切到别的 App 就恢复。这把键盘（新款主板）的固件不会把单按 FN 发给电脑：按住 FN 再按一个多媒体键（如 FN+F1），FN 就算测过。"
                     : "正在直接读取键盘信号，测试期间系统快捷键暂停（F11 不会显示桌面），切到别的 App 就恢复。FN 键本身不发给电脑：按住 FN 再按一个多媒体键（如 FN+F1），FN 就算测过；刷了带 FN 通知的增强固件后可以直接按。")
                    .font(.caption).foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("现在只能收到系统转交给本窗口的按键：F11 这类被系统快捷键占用的键、Num Lock 和 FN 测不到。打开“输入监控”权限后可以直接读取键盘信号。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(access == .denied ? "打开系统设置…" : "允许输入监控") { requestAccess() }
                        if access == .denied {
                            Button("我已打开") { refreshAccess() }
                            // 系统改了输入监控权限后，有时要重新打开程序才生效
                            Button("重新打开驱动") { relaunch() }
                        }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .layoutPriority(1)
            }
            Spacer()
            Button("重新开始") {
                tested = []; counts = [:]; last = []; fnTested = 0; fnDown = false; celebrateStart = nil
            }
            .disabled(tested.isEmpty && fnTested == 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("最近按下")
            if last.isEmpty {
                Text("等待按键…").foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(last.enumerated()), id: \.offset) { i, e in
                            HStack {
                                KeyChip(text: e.name, accent: i == 0)
                                Spacer()
                                if i < last.count - 1 {
                                    let gap = e.time.timeIntervalSince(last[i + 1].time) * 1000
                                    Text(gap < 1000 ? "+\(Int(gap)) ms" : "")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(gap < 40 ? Color.orange : Color.secondary)
                                        .help(gap < 40 ? "两次按键间隔很短，可能是连击" : "")
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 280)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
    }

    // MARK: 事件监听

    private func startMonitor() {
        refreshAccess()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            guard let hid = MacKeyCodes.hid[event.keyCode] else { return event }
            // 有权限时按键由 HID 报告统计，这里只负责吞掉事件
            if !useHID {
                switch event.type {
                case .keyDown:
                    if !event.isARepeat { down(hid) }
                case .keyUp:
                    pressed.remove(hid)
                case .flagsChanged:
                    if pressed.contains(hid) { pressed.remove(hid) } else { down(hid) }
                default: break
                }
            }
            // 吞掉事件：测试时不要触发快捷键或发出提示音（⌘Q 等系统组合仍然有效）
            return event.modifierFlags.contains(.command) && event.type == .keyDown && hid != 0xE3 && hid != 0xE7 ? event : nil
        }
    }

    private func startHID() {
        listener.onKey = { hid, isDown in
            if isDown {
                if !pressed.contains(hid) { down(hid) }
            } else {
                pressed.remove(hid)
            }
        }
        listener.onConsumer = { usage in
            fnTested += 1
            last.insert(("FN + 多媒体 0x\(String(usage, radix: 16, uppercase: true))", .now), at: 0)
            if last.count > 40 { last.removeLast() }
        }
        listener.onVendor = { p in
            guard p.count >= 2, p[0] == HIDKeyListener.fnNotifyCode else { return }
            fnDirect = true
            if p[1] != 0 {
                if !fnDown {
                    fnDown = true
                    fnTested += 1
                    last.insert(("FN", .now), at: 0)
                    if last.count > 40 { last.removeLast() }
                }
            } else {
                fnDown = false
            }
        }
        listener.start()
    }

    private func refreshAccess() {
        access = HIDKeyListener.access
        if useHID { startHID() } else { listener.stop() }
    }

    private func requestAccess() {
        if access == .denied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
        } else {
            HIDKeyListener.requestAccess()
            refreshAccess()
        }
    }

    private func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func down(_ hid: UInt8) {
        pressed.insert(hid)
        tested.insert(hid)
        counts[hid, default: 0] += 1
        last.insert((HIDKeys.name(hid), .now), at: 0)
        if last.count > 40 { last.removeLast() }
    }

    private func stopMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        listener.stop()
        pressed = []
    }
}

/// macOS 虚拟键码 → HID 键码
enum MacKeyCodes {
    static let hid: [UInt16: UInt8] = [
        0x00: 0x04, 0x01: 0x16, 0x02: 0x07, 0x03: 0x09, 0x04: 0x0B, 0x05: 0x0A, 0x06: 0x1D, 0x07: 0x1B,
        0x08: 0x06, 0x09: 0x19, 0x0A: 0x64, 0x0B: 0x05, 0x0C: 0x14, 0x0D: 0x1A, 0x0E: 0x08, 0x0F: 0x15,
        0x10: 0x1C, 0x11: 0x17, 0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x16: 0x23, 0x17: 0x22,
        0x18: 0x2E, 0x19: 0x26, 0x1A: 0x24, 0x1B: 0x2D, 0x1C: 0x25, 0x1D: 0x27, 0x1E: 0x30, 0x1F: 0x12,
        0x20: 0x18, 0x21: 0x2F, 0x22: 0x0C, 0x23: 0x13, 0x24: 0x28, 0x25: 0x0F, 0x26: 0x0D, 0x27: 0x34,
        0x28: 0x0E, 0x29: 0x33, 0x2A: 0x31, 0x2B: 0x36, 0x2C: 0x38, 0x2D: 0x11, 0x2E: 0x10, 0x2F: 0x37,
        0x30: 0x2B, 0x31: 0x2C, 0x32: 0x35, 0x33: 0x2A, 0x35: 0x29,
        0x36: 0xE7, 0x37: 0xE3, 0x38: 0xE1, 0x39: 0x39, 0x3A: 0xE2, 0x3B: 0xE0, 0x3C: 0xE5, 0x3D: 0xE6, 0x3E: 0xE4,
        0x41: 0x63, 0x43: 0x55, 0x45: 0x57, 0x47: 0x53, 0x4B: 0x54, 0x4C: 0x58, 0x4E: 0x56,
        0x52: 0x62, 0x53: 0x59, 0x54: 0x5A, 0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E, 0x59: 0x5F, 0x5B: 0x60, 0x5C: 0x61,
        0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40, 0x63: 0x3C, 0x64: 0x41, 0x65: 0x42, 0x67: 0x44, 0x69: 0x68,
        0x6B: 0x69, 0x6D: 0x43, 0x6F: 0x45, 0x71: 0x6A, 0x72: 0x49, 0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C,
        0x76: 0x3D, 0x77: 0x4D, 0x78: 0x3B, 0x79: 0x4E, 0x7A: 0x3A, 0x7B: 0x50, 0x7C: 0x4F, 0x7D: 0x51, 0x7E: 0x52,
    ]
}

/// 苹果健康圆环那样的进度环
private struct ProgressRing: View {
    let done: Int
    let total: Int
    var celebrations = 0
    private var f: Double { total == 0 ? 0 : Double(done) / Double(total) }
    var body: some View {
        ZStack {
            Circle().stroke(Color.green.opacity(0.15), lineWidth: 11)
            Circle()
                .trim(from: 0, to: f)
                .stroke(AngularGradient(colors: [Color(red: 0.2, green: 0.8, blue: 0.45), .green, Color(red: 0.55, green: 0.95, blue: 0.4)], center: .center),
                        style: StrokeStyle(lineWidth: 11, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.spring(response: 0.5, dampingFraction: 0.8), value: f)
            if total > 0 && done == total {
                // 全部通过：中间换成对勾，每次庆祝弹一下
                Image(systemName: "checkmark")
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: celebrations)
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
            } else {
                VStack(spacing: 0) {
                    Text("\(done)").font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText())
                    Text("/ \(total)").font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                }
                .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.6), value: done == total)
        .frame(width: 92, height: 92)
    }
}

/// 庆祝用的彩纸：从键盘上方喷出，带重力、旋转，最后淡出
private struct ConfettiView: View {
    let start: Date
    let duration: Double

    private struct Piece {
        let x0: Double, vx: Double, vy: Double, spin: Double, phase: Double, size: CGSize, color: Color, delay: Double
    }

    private let pieces: [Piece] = {
        var g = SystemRandomNumberGenerator()
        let colors: [Color] = [.green, Color(red: 0.55, green: 0.95, blue: 0.4), .yellow, .orange, .pink, .cyan, .white]
        return (0..<90).map { _ in
            Piece(x0: Double.random(in: 0.05...0.95, using: &g),
                  vx: Double.random(in: -0.18...0.18, using: &g),
                  vy: Double.random(in: -1.25 ... -0.55, using: &g),
                  spin: Double.random(in: -9...9, using: &g),
                  phase: Double.random(in: 0...6.28, using: &g),
                  size: CGSize(width: Double.random(in: 5...9, using: &g), height: Double.random(in: 9...15, using: &g)),
                  color: colors.randomElement(using: &g)!,
                  delay: Double.random(in: 0...0.35, using: &g))
        }
    }()

    var body: some View {
        TimelineView(.animation) { tl in
            Canvas { ctx, size in
                let t = tl.date.timeIntervalSince(start)
                for p in pieces {
                    let lt = t - p.delay
                    guard lt > 0 else { continue }
                    // 以高度为单位：从底部附近往上喷，重力往下拉
                    let x = (p.x0 + p.vx * lt) * size.width
                    let y = size.height * (0.85 + p.vy * lt + 0.95 * lt * lt)
                    guard y < size.height + 20 else { continue }
                    let fade = max(0, min(1, (duration - t) / 0.6))
                    var c = ctx
                    c.opacity = fade
                    c.translateBy(x: x, y: y)
                    c.rotate(by: .radians(p.phase + p.spin * lt))
                    // 翻转：宽度随时间缩放，像纸片在空中翻
                    let flip = abs(cos(p.phase + lt * 7))
                    let r = CGRect(x: -p.size.width * flip / 2, y: -p.size.height / 2, width: p.size.width * flip, height: p.size.height)
                    c.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(p.color))
                }
            }
        }
    }
}
