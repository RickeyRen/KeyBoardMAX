import SwiftUI

struct LightingView: View {
    @Environment(KeyboardStore.self) private var store

    enum Target: String, CaseIterable { case main = "主灯效", side = "侧灯" }
    @State private var target: Target = .main
    @State private var main = LightSetting()
    @State private var side = LightSetting()
    /// 主灯、侧灯各一个：快速先改主灯再改侧灯时，后一个不能把前一个的写入取消掉
    @State private var pendingMain: Task<Void, Never>?
    @State private var pendingSide: Task<Void, Never>?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                if store.options.lightOff || (store.colorway.hasSideLight && store.options.sideLightOff) {
                    lightsOffNotice
                }
                PreviewStage(dark: true) {
                    KeyboardDisplay(layout: store.layout, light: main, sideLight: side)
                }

                // Y98 没有侧灯，只有 D98 才显示主灯效 / 侧灯切换
                if store.colorway.hasSideLight {
                    Picker("调节对象", selection: $target) {
                        ForEach(Target.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                HStack(alignment: .top, spacing: 20) {
                    EffectGrid(modes: target == .main ? LightMode.all : LightMode.side,
                               selected: binding.mode)
                    ParameterPanel(setting: binding)
                        .frame(width: 320)
                }
            }
            .padding(24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            main = store.light; side = store.sideLight; loaded = true
        }
        .task { await store.refreshOptions() }
        .onChange(of: store.light) { _, v in if pendingMain == nil { main = v } }
        .onChange(of: store.sideLight) { _, v in if pendingSide == nil { side = v } }
        .onChange(of: main) { _, v in schedule(v, side: false) }
        .onChange(of: side) { _, v in schedule(v, side: true) }
    }

    /// 键盘上的灯光开关（旧款主板 Fn + Delete）关掉了灯：选什么灯效都不会亮，驱动读到的灯效照旧
    private var lightsOffNotice: some View {
        let mainOff = store.options.lightOff
        let sideOff = store.colorway.hasSideLight && store.options.sideLightOff
        let what = mainOff && sideOff ? "主灯和侧灯" : mainOff ? "灯光" : "侧灯"
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: "lightbulb.slash.fill")
                .font(.title2).foregroundStyle(.orange)
                .frame(width: 40, height: 40)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text("\(what)被键盘上的开关关掉了").font(.headline)
                Text("多半是按到了 Fn + Delete（灯光开关，再按一次就亮）。这个开关存在键盘里，拔线、断电都不会恢复；关着的时候选什么灯效都不亮。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if mainOff {
                Button("打开灯光") { Task { await store.turnLightsOn(side: false) } }
                    .buttonStyle(.borderedProminent)
            }
            if sideOff {
                Button("打开侧灯") { Task { await store.turnLightsOn(side: true) } }
                    .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.orange.opacity(0.25)))
        .disabled(store.busy)
    }

    private var binding: Binding<LightSetting> { target == .side && store.colorway.hasSideLight ? $side : $main }

    /// 停手 0.35 秒后再写入键盘，拖动时预览立刻变化、键盘不会被狂发命令
    private func schedule(_ v: LightSetting, side isSide: Bool) {
        guard loaded, v != (isSide ? store.sideLight : store.light) else { return }
        (isSide ? pendingSide : pendingMain)?.cancel()
        let task = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let ok = await store.applyLight(v, side: isSide)
            // 期间又有新的修改：交给新任务，不动它
            guard !Task.isCancelled else { return }
            if isSide { pendingSide = nil } else { pendingMain = nil }
            // 没写进去：预览退回键盘上实际的灯效，不能显示一个键盘上没有的效果（错误提示在底部状态条）
            if !ok {
                if isSide { side = store.sideLight } else { main = store.light }
            }
        }
        if isSide { pendingSide = task } else { pendingMain = task }
    }
}

/// 展台：衬托键盘。跟着系统外观走（浅色是浅灰影棚，深色是黑色舞台）；灯光页固定用深色，灯才看得清
struct PreviewStage<Content: View>: View {
    var dark = false
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { dark || scheme == .dark }

    var body: some View {
        content
            .padding(.horizontal, 28).padding(.vertical, 26)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(isDark
                          ? RadialGradient(colors: [Color(white: 0.16), Color(white: 0.06)], center: .center, startRadius: 40, endRadius: 700)
                          : RadialGradient(colors: [Color(white: 0.99), Color(white: 0.90)], center: .top, startRadius: 40, endRadius: 760))
            )
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.07)))
            .shadow(color: .black.opacity(isDark ? 0.18 : 0.06), radius: 14, y: 6)
            .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

// MARK: - 效果网格

private struct EffectGrid: View {
    let modes: [LightMode]
    @Binding var selected: UInt8

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("效果", detail: "\(modes.count) 种")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                ForEach(modes) { m in
                    EffectCard(mode: m, selected: selected == m.id) { selected = m.id }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct EffectCard: View {
    let mode: LightMode
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: mode.icon)
                    .font(.system(size: 19, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(height: 24)
                Text(mode.name).font(.callout.weight(selected ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.85))
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hover ? 0.08 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.06), lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.15), value: selected)
    }
}

// MARK: - 参数

private struct ParameterPanel: View {
    @Binding var setting: LightSetting
    private var mode: LightMode? { LightMode.find(setting.mode) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: mode?.icon ?? "lightbulb")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(mode?.name ?? "灯效").font(.headline)
                    Text(setting.mode == 0 ? "背光已关闭" : "调整后立即写入键盘").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.bottom, 16)

            if setting.mode == 0 {
                Text("在左边选一个效果打开背光。").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    LevelControl(title: "亮度", icon: "sun.max.fill", value: $setting.brightness, max: LightSetting.maxBrightness)
                    if mode?.hasSpeed ?? true {
                        LevelControl(title: "速度", icon: "gauge.with.dots.needle.50percent", value: $setting.speed, max: LightSetting.maxSpeed)
                    }
                    if let opts = mode?.options, !opts.isEmpty {
                        PanelGroup("方向") {
                            ChipPicker(options: opts, selection: $setting.option)
                        }
                    }
                    if mode?.hasColor ?? true {
                        PanelGroup("颜色") { ColorSection(setting: $setting) }
                    }
                }
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(0.035))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .animation(.easeOut(duration: 0.18), value: setting.rainbow)
        .animation(.easeOut(duration: 0.18), value: setting.mode)
    }
}

/// 面板里的一组：小标题 + 内容，上面一条细分隔线
private struct PanelGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.6).padding(.bottom, 4)
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            content
        }
    }
}

/// 0...max 的档位滑杆：细轨道 + 刻度点 + 圆形滑块，点或拖都行（键盘只有 5 档）
struct LevelControl: View {
    let title: String
    let icon: String
    @Binding var value: UInt8
    let max: UInt8
    @State private var dragging = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption).foregroundStyle(.secondary).frame(width: 16)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text("\(value) / \(max)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .contentTransition(.numericText())
            }
            GeometryReader { geo in
                let knob = 18.0
                let w = geo.size.width - knob
                let step = w / Double(max)
                let x = knob / 2 + step * Double(value)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10)).frame(height: 6)
                        .padding(.horizontal, knob / 2 - 3)
                    Capsule().fill(Color.accentColor.gradient)
                        .frame(width: Swift.max(6, x - knob / 2 + 6), height: 6)
                        .padding(.leading, knob / 2 - 3)
                    ForEach(0...Int(max), id: \.self) { i in
                        Circle()
                            .fill(i <= Int(value) ? Color.white.opacity(0.75) : Color.primary.opacity(0.28))
                            .frame(width: 3, height: 3)
                            .position(x: knob / 2 + step * Double(i), y: geo.size.height / 2)
                    }
                    Circle()
                        .fill(.white)
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .overlay(Circle().strokeBorder(.black.opacity(0.08)))
                        .scaleEffect(dragging ? 1.12 : 1)
                        .position(x: x, y: geo.size.height / 2)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        dragging = true
                        let v = UInt8(Swift.min(Double(max), Swift.max(0, ((g.location.x - knob / 2) / step).rounded())))
                        if v != value { value = v }
                    }
                    .onEnded { _ in dragging = false })
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: value)
                .animation(.easeOut(duration: 0.12), value: dragging)
            }
            .frame(height: 22)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityValue("\(value)")
            .accessibilityAdjustableAction { dir in
                switch dir {
                case .increment: if value < max { value += 1 }
                case .decrement: if value > 0 { value -= 1 }
                @unknown default: break
                }
            }
        }
    }
}

/// 等宽的选项块（方向）：比系统分段控件宽度可控、选中态更清楚
private struct ChipPicker: View {
    let options: [String]
    @Binding var selection: UInt8
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { i, name in
                let on = selection == UInt8(i)
                Button { selection = UInt8(i) } label: {
                    Text(name)
                        .font(.callout.weight(on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.white : Color.primary.opacity(0.8))
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.accentColor.gradient)
                                    .matchedGeometryEffect(id: "chip", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: selection)
    }
}

/// 颜色：炫彩、8 个预设色、自定义色排成一整齐的色板，下面写当前选中的是什么
private struct ColorSection: View {
    @Binding var setting: LightSetting
    private static let palette = RGB.presets + [.white]
    private static let names = ["红", "橙", "黄", "绿", "青", "蓝", "紫", "白"]

    private var isCustom: Bool { !setting.rainbow && !Self.palette.contains(setting.color) }

    private var caption: String {
        if setting.rainbow { return "炫彩 · 彩虹色循环" }
        if let i = Self.palette.firstIndex(of: setting.color) { return Self.names[i] }
        return String(format: "自定义 · #%02X%02X%02X", setting.color.r, setting.color.g, setting.color.b)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 10) {
                Swatch(fill: AnyShapeStyle(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center)),
                       selected: setting.rainbow, help: "炫彩") { setting.rainbow = true }
                ForEach(Array(Self.palette.enumerated()), id: \.offset) { i, c in
                    Swatch(fill: AnyShapeStyle(Color(rgb: c)), selected: !setting.rainbow && setting.color == c, help: Self.names[i]) {
                        setting.rainbow = false; setting.color = c
                    }
                }
                CustomSwatch(color: setting.color, selected: isCustom) { c in
                    setting.rainbow = false; setting.color = c
                }
            }
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct Swatch: View {
    let fill: AnyShapeStyle
    let selected: Bool
    var help = ""
    var symbol: String?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Circle().fill(fill)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
                .overlay {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 26, height: 26)
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                .scaleEffect(hover && !selected ? 1.08 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// 自定义颜色：和色板一样的圆，点开系统取色器
private struct CustomSwatch: View {
    let color: RGB
    let selected: Bool
    let onPick: (RGB) -> Void

    var body: some View {
        Swatch(fill: selected ? AnyShapeStyle(Color(rgb: color)) : AnyShapeStyle(Color.primary.opacity(0.08)),
               selected: selected, help: "自定义颜色", symbol: selected ? nil : "eyedropper.halffull") {
            ColorPanelBridge.shared.open(initial: color, onPick: onPick)
        }
    }
}

/// 打开系统颜色面板，选色时回调（拖动取色器会连续回调，外面已经做了防抖再写键盘）
@MainActor
private final class ColorPanelBridge: NSObject {
    static let shared = ColorPanelBridge()
    private var onPick: ((RGB) -> Void)?

    func open(initial: RGB, onPick: @escaping (RGB) -> Void) {
        self.onPick = nil
        let p = NSColorPanel.shared
        p.showsAlpha = false
        p.isContinuous = true
        p.color = NSColor(Color(rgb: initial))
        p.setTarget(self)
        p.setAction(#selector(changed(_:)))
        self.onPick = onPick
        NSApp.activate()          // 颜色面板在应用不活跃时会自动隐藏
        p.orderFront(nil)
    }

    @objc private func changed(_ sender: NSColorPanel) {
        onPick?(RGB(color: Color(nsColor: sender.color)))
    }
}

struct SectionTitle: View {
    let title: String
    var detail: String?
    init(_ title: String, detail: String? = nil) { self.title = title; self.detail = detail }
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.weight(.semibold))
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            Spacer()
        }
    }
}

extension LightMode {
    var icon: String {
        switch id {
        case 0: "lightbulb.slash"
        case 1: "lightbulb.max.fill"
        case 2: "aqi.medium"
        case 3: "rainbow"
        case 4: "water.waves"
        case 5: "dot.radiowaves.left.and.right"
        case 6: "drop.fill"
        case 7: "scribble.variable"
        case 8: "hand.tap.fill"
        case 9: "arrow.down.forward.and.arrow.up.backward"
        case 10: "waveform"
        case 11: "camera.aperture"
        case 12: "rectangle.split.3x1"
        case 14: "laser.burst"
        case 15: "arrow.triangle.2.circlepath"
        case 16: "sparkles"
        case 17: "cloud.rain.fill"
        case 18: "sparkle"
        case 19: "hand.raised.slash.fill"
        case 23: "tram.fill"
        case 24: "fireworks"
        default: "lightbulb"
        }
    }
}

extension Color {
    init(rgb: RGB) { self.init(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255) }
}

extension RGB {
    init(color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: UInt8((ns.redComponent * 255).rounded()), g: UInt8((ns.greenComponent * 255).rounded()), b: UInt8((ns.blueComponent * 255).rounded()))
    }
}
