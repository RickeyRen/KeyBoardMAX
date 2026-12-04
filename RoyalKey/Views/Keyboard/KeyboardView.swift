import SwiftUI

/// 每个键的附加状态（选中、已改键、按键测试等）
struct KeyDecoration {
    enum Highlight { case none, selected, remapped, disabled, pressed, tested, celebrate }
    var highlight: Highlight = .none
    var sublabel: String?
    var dimmed = false
}

/// 正上方平视的键盘：外壳、键帽、每键 RGB 光晕、侧灯，配色跟着这把键盘走。改键、按键测试用（字看得清、好点）。
struct KeyboardView: View {
    let layout: KeyboardLayout
    var colorway: KeyboardColorway
    /// 非 nil 时按这个灯效动态模拟背光
    var light: LightSetting?
    var sideLight: LightSetting?
    var decoration: (Int, KeyboardLayout.Key) -> KeyDecoration
    var onTap: ((Int, KeyboardLayout.Key) -> Void)?

    @State private var hovered: Int?
    private let simulator: LightSimulator

    init(layout: KeyboardLayout, colorway: KeyboardColorway = .d98Black, light: LightSetting? = nil, sideLight: LightSetting? = nil,
         decoration: @escaping (Int, KeyboardLayout.Key) -> KeyDecoration = { _, _ in KeyDecoration() },
         onTap: ((Int, KeyboardLayout.Key) -> Void)? = nil) {
        self.layout = layout
        self.colorway = colorway
        self.light = light
        self.sideLight = sideLight
        self.decoration = decoration
        self.onTap = onTap
        self.simulator = LightSimulator(layout: layout)
    }

    private var animating: Bool { (light?.mode ?? 0) > 1 || (light?.mode == 1 && light?.rainbow == true) || (sideLight?.mode ?? 0) > 1 }

    var body: some View {
        GeometryReader { geo in
            let g = Geometry(size: geo.size, layout: layout)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !animating)) { tl in
                Canvas { ctx, _ in
                    draw(ctx, g, t: tl.date.timeIntervalSinceReferenceDate)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard onTap != nil else { return }
                if case let .active(p) = phase { hovered = g.hit(p) } else { hovered = nil }
            }
            .gesture(SpatialTapGesture().onEnded { v in
                if let i = g.hit(v.location) { onTap?(i, layout.keys[i]) }
            })
        }
        .aspectRatio(Geometry.aspect(layout), contentMode: .fit)
        // 键是画在 Canvas 上的，读屏看不到；能点选键的时候（改键、按键测试）给每个键一个读屏按钮
        .accessibilityElement(children: onTap == nil ? .ignore : .contain)
        .accessibilityLabel("\(colorway.shortName) 键盘")
        .accessibilityChildren {
            if let onTap {
                ForEach(Array(layout.keys.enumerated()), id: \.offset) { i, k in
                    let d = decoration(i, k)
                    Button(k.displayName) { onTap(i, k) }
                        .accessibilityValue(d.sublabel ?? "")
                }
            }
        }
    }

    // MARK: 几何

    struct Geometry {
        static let pad = 16.0
        static func aspect(_ l: KeyboardLayout) -> CGFloat { (l.width + pad * 2) / (l.height + pad * 2) }

        let scale: Double
        let origin: CGPoint
        let layout: KeyboardLayout

        init(size: CGSize, layout: KeyboardLayout) {
            self.layout = layout
            let w = layout.width + Self.pad * 2, h = layout.height + Self.pad * 2
            scale = min(size.width / w, size.height / h)
            origin = CGPoint(x: (size.width - w * scale) / 2, y: (size.height - h * scale) / 2)
        }

        var caseRect: CGRect {
            CGRect(x: origin.x, y: origin.y,
                   width: (layout.width + Self.pad * 2) * scale, height: (layout.height + Self.pad * 2) * scale)
        }

        func rect(_ k: KeyboardLayout.Key) -> CGRect {
            CGRect(x: origin.x + (k.x + Self.pad) * scale, y: origin.y + (k.y + Self.pad) * scale,
                   width: k.w * scale, height: k.h * scale)
        }

        func hit(_ p: CGPoint) -> Int? {
            layout.keys.firstIndex { rect($0).insetBy(dx: -2, dy: -2).contains(p) }
        }
    }

    // MARK: 绘制

    private func draw(_ ctx: GraphicsContext, _ g: Geometry, t: Double) {
        let s = g.scale
        let caseRect = g.caseRect
        let casePath = Path(roundedRect: caseRect, cornerRadius: 14 * s)

        let pal = colorway.palette
        let caseTop = Color(nsColor: pal.caseTop)
        // 投影 + 外壳（底下露出一圈下壳颜色）+ 顶面高光
        var shadow = ctx
        shadow.addFilter(.blur(radius: 14 * s))
        shadow.fill(Path(roundedRect: caseRect.offsetBy(dx: 0, dy: 8 * s).insetBy(dx: 10 * s, dy: 4 * s), cornerRadius: 14 * s),
                    with: .color(.black.opacity(0.35)))
        ctx.fill(Path(roundedRect: caseRect.offsetBy(dx: 0, dy: 2.5 * s), cornerRadius: 14 * s), with: .color(Color(nsColor: pal.caseBase)))
        ctx.fill(casePath, with: .linearGradient(
            Gradient(colors: [caseTop.blend(with: .white, by: 0.10), caseTop, caseTop.blend(with: .black, by: 0.10)]),
            startPoint: CGPoint(x: caseRect.midX, y: caseRect.minY), endPoint: CGPoint(x: caseRect.midX, y: caseRect.maxY)))
        ctx.stroke(casePath, with: .color(.white.opacity(0.10)), lineWidth: 1)
        // 侧灯：外壳左右两侧的光带（画在外壳之上：一条亮线 + 向外的光晕）
        if let side = sideLight {
            let c = LightSimulator.side(side, t: t)
            if c.w > 0.01 {
                let color = Color(red: c.x, green: c.y, blue: c.z)
                let h = caseRect.height - 40 * s
                let strips = [caseRect.minX + 1.5 * s, caseRect.maxX - 4.5 * s].map {
                    Path(roundedRect: CGRect(x: $0, y: caseRect.minY + 20 * s, width: 3 * s, height: h), cornerRadius: 1.5 * s)
                }
                var glow = ctx
                glow.addFilter(.blur(radius: 9 * s))
                for p in strips { glow.fill(p, with: .color(color.opacity(c.w))) }
                for p in strips { ctx.fill(p, with: .color(color.opacity(0.35 + 0.65 * c.w))) }
            }
        }

        // 内衬（定位板）
        let plate = caseRect.insetBy(dx: 9 * s, dy: 9 * s)
        ctx.fill(Path(roundedRect: plate, cornerRadius: 8 * s), with: .color(Color(nsColor: pal.plate).blend(with: .black, by: 0.18)))

        // 背光
        let colors = light.map { simulator.colors($0, t: t) }
        if let colors {
            var glow = ctx
            glow.addFilter(.blur(radius: 5 * s))
            for (i, k) in layout.keys.enumerated() where colors[i].w > 0.02 {
                let c = colors[i]
                glow.fill(Path(roundedRect: g.rect(k).insetBy(dx: -2 * s, dy: -2 * s), cornerRadius: 4 * s),
                          with: .color(Color(red: c.x, green: c.y, blue: c.z).opacity(min(1, c.w * 1.1))))
            }
        }

        // 键帽
        for (i, k) in layout.keys.enumerated() {
            let r = g.rect(k).insetBy(dx: 1.2 * s, dy: 1.2 * s)
            let deco = decoration(i, k)
            let lit = colors?[i]
            drawKey(ctx, rect: r, key: k, deco: deco, lit: lit, hovered: hovered == i, s: s, pal: pal)
        }
    }

    private func drawKey(_ ctx: GraphicsContext, rect r: CGRect, key: KeyboardLayout.Key, deco: KeyDecoration,
                         lit: SIMD4<Double>?, hovered: Bool, s: Double, pal: KeyboardColorway.Palette) {
        let radius = 3.5 * s
        let outer = Path(roundedRect: r, cornerRadius: radius)
        let top = r.insetBy(dx: 2.2 * s, dy: 1.6 * s).offsetBy(dx: 0, dy: -0.8 * s)
        let topPath = Path(roundedRect: top, cornerRadius: radius * 0.8)

        let accent = KeyboardColorway.isAccent(key)
        var faceTone = Color(nsColor: accent ? pal.accentCap : pal.alphaCap)
        var sideTone = faceTone.blend(with: .black, by: 0.28)
        var legend = Color(nsColor: accent ? pal.accentLegend : pal.alphaLegend)
        var ring: (Color, Double)?

        switch deco.highlight {
        case .none: break
        case .selected:
            ring = (.accentColor, 2.2)
        case .remapped:
            faceTone = Color.accentColor.blend(with: Color(white: 0.2), by: 0.55)
            sideTone = Color.accentColor.blend(with: Color(white: 0.1), by: 0.7)
        case .disabled:
            faceTone = Color(red: 0.36, green: 0.13, blue: 0.14)
            sideTone = Color(red: 0.22, green: 0.08, blue: 0.09)
            legend = Color(red: 1, green: 0.6, blue: 0.6)
        case .pressed:
            faceTone = Color.accentColor
            sideTone = Color.accentColor.blend(with: .black, by: 0.4)
            legend = .white
        case .tested:
            faceTone = Color(red: 0.13, green: 0.36, blue: 0.22)
            sideTone = Color(red: 0.08, green: 0.22, blue: 0.13)
            legend = Color(red: 0.7, green: 1, blue: 0.8)
        case .celebrate:
            faceTone = Color(red: 0.3, green: 0.95, blue: 0.55)
            sideTone = Color(red: 0.12, green: 0.55, blue: 0.3)
            legend = .white
        }
        if hovered && deco.highlight != .selected { ring = (Color.accentColor.opacity(0.7), 1.4) }

        // 背光透过键帽：透光字符染上灯色（D98 侧刻透光；Y98 不透光，字符保持原色）
        if let lit, lit.w > 0.05, deco.highlight == .none, pal.sideLegends {
            // 直接算，避免每帧每键做 NSColor 转换
            let f = 0.35 * (1 - lit.w)
            legend = Color(red: lit.x + (1 - lit.x) * f, green: lit.y + (1 - lit.y) * f, blue: lit.z + (1 - lit.z) * f)
                .opacity(0.55 + 0.45 * lit.w)
        }

        ctx.fill(outer, with: .color(sideTone))
        ctx.fill(topPath, with: .linearGradient(
            Gradient(colors: [faceTone.blend(with: .white, by: 0.06), faceTone]),
            startPoint: CGPoint(x: top.midX, y: top.minY), endPoint: CGPoint(x: top.midX, y: top.maxY)))
        if let ring { ctx.stroke(outer.insetBy(-1 * s), with: .color(ring.0), lineWidth: ring.1) }

        let opacity = deco.dimmed ? 0.35 : 1
        let name = key.displayName
        let fontSize = max(6, min(9.5, (name.count > 4 ? 6.8 : 8.6)) * s)
        if let sub = deco.sublabel {
            ctx.draw(Text(name).font(.system(size: fontSize * 0.85, weight: .medium)).foregroundStyle(legend.opacity(0.6 * opacity)),
                     at: CGPoint(x: top.midX, y: top.minY + top.height * 0.3))
            ctx.draw(Text(sub).font(.system(size: fontSize * 0.95, weight: .bold)).foregroundStyle(Color.white.opacity(opacity)),
                     at: CGPoint(x: top.midX, y: top.minY + top.height * 0.68))
        } else {
            ctx.draw(Text(name).font(.system(size: fontSize, weight: .medium)).foregroundStyle(legend.opacity(opacity)),
                     at: CGPoint(x: top.midX, y: top.midY))
        }
    }
}

private extension Path {
    func insetBy(_ d: Double) -> Path {
        Path(roundedRect: boundingRect.insetBy(dx: d, dy: d), cornerRadius: 4)
    }
}

extension Color {
    /// macOS 14 没有 Color.mix，自己按 sRGB 线性插值
    func blend(with other: Color, by f: Double) -> Color {
        let a = NSColor(self).usingColorSpace(.sRGB) ?? .gray
        let b = NSColor(other).usingColorSpace(.sRGB) ?? .gray
        return Color(red: a.redComponent + (b.redComponent - a.redComponent) * f,
                     green: a.greenComponent + (b.greenComponent - a.greenComponent) * f,
                     blue: a.blueComponent + (b.blueComponent - a.blueComponent) * f)
    }
}
