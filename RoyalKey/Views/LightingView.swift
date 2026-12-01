import SwiftUI

struct LightingView: View {
    @Environment(KeyboardStore.self) private var store

    enum Target: String, CaseIterable { case main = "主灯效", side = "侧灯" }
    @State private var target: Target = .main
    @State private var main = LightSetting()
    @State private var side = LightSetting()
    @State private var pending: Task<Void, Never>?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                PreviewStage(dark: true) {
                    KeyboardDisplay(layout: store.layout, light: main, sideLight: side)
                }

                Picker("", selection: $target) {
                    ForEach(Target.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)

                HStack(alignment: .top, spacing: 20) {
                    EffectGrid(modes: target == .main ? LightMode.all : LightMode.side,
                               selected: binding.mode)
                    ParameterPanel(setting: binding)
                        .frame(width: 300)
                }
            }
            .padding(24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            main = store.light; side = store.sideLight; loaded = true
        }
        .onChange(of: store.light) { _, v in if pending == nil { main = v } }
        .onChange(of: store.sideLight) { _, v in if pending == nil { side = v } }
        .onChange(of: main) { _, v in schedule(v, side: false) }
        .onChange(of: side) { _, v in schedule(v, side: true) }
    }

    private var binding: Binding<LightSetting> { target == .main ? $main : $side }

    /// 停手 0.35 秒后再写入键盘，拖动时预览立刻变化、键盘不会被狂发命令
    private func schedule(_ v: LightSetting, side isSide: Bool) {
        guard loaded, v != (isSide ? store.sideLight : store.light) else { return }
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await store.applyLight(v, side: isSide)
            pending = nil
        }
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
                    .font(.system(size: 20, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .frame(height: 24)
                Text(mode.name).font(.callout)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(hover ? 0.16 : 0.09)))
            )
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.accentColor : .clear, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

// MARK: - 参数

private struct ParameterPanel: View {
    @Binding var setting: LightSetting
    private var mode: LightMode? { LightMode.find(setting.mode) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle(mode?.name ?? "灯效", detail: setting.mode == 0 ? "已关闭" : nil)

            if setting.mode == 0 {
                Text("选一个效果打开背光。").foregroundStyle(.secondary)
            } else {
                LevelControl(title: "亮度", icon: "sun.max.fill", value: $setting.brightness, max: LightSetting.maxBrightness)
                if mode?.hasSpeed ?? true {
                    LevelControl(title: "速度", icon: "hare.fill", value: $setting.speed, max: LightSetting.maxSpeed)
                }
                if let opts = mode?.options, !opts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("方向").font(.subheadline).foregroundStyle(.secondary)
                        Picker("", selection: $setting.option) {
                            ForEach(Array(opts.enumerated()), id: \.offset) { Text($1).tag(UInt8($0)) }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }
                }
                if mode?.hasColor ?? true {
                    ColorSection(setting: $setting)
                }
            }
        }
        .padding(18)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
    }
}

/// 0...max 的档位控件：一排可点击的格子，比滑块更直观（键盘只有 5 档）
struct LevelControl: View {
    let title: String
    let icon: String
    @Binding var value: UInt8
    let max: UInt8

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text("\(value)/\(max)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                ForEach(0...Int(max), id: \.self) { i in
                    Button { value = UInt8(i) } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(i <= Int(value) ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.18)))
                            .frame(height: 18 + Double(i) * 3)
                            .frame(maxHeight: 30, alignment: .bottom)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(title) \(i)")
                }
            }
            .frame(height: 30, alignment: .bottom)
        }
    }
}

private struct ColorSection: View {
    @Binding var setting: LightSetting

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("颜色").font(.subheadline).foregroundStyle(.secondary)
            Toggle(isOn: $setting.rainbow) {
                HStack(spacing: 6) {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                        .frame(width: 14, height: 14)
                    Text("炫彩（彩虹色）")
                }
            }
            .toggleStyle(.switch)

            if !setting.rainbow {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 8), count: 7), alignment: .leading, spacing: 8) {
                    ForEach(RGB.presets + [.white], id: \.self) { c in
                        Swatch(color: c, selected: setting.color == c) { setting.color = c }
                    }
                }
                ColorPicker(selection: Binding(get: { Color(rgb: setting.color) }, set: { setting.color = RGB(color: $0) }),
                            supportsOpacity: false) {
                    Text("自定义颜色")
                }
            }
        }
    }
}

private struct Swatch: View {
    let color: RGB
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Circle().fill(Color(rgb: color))
                .frame(width: 24, height: 24)
                .overlay(Circle().stroke(.black.opacity(0.15)))
                .padding(2)
                .overlay(Circle().stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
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
