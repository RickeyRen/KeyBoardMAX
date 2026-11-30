import SwiftUI
import SceneKit

/// 3D 键盘：程序生成的外壳和键帽，真实按键会跟着下沉，背光和侧灯按当前灯效发光。
/// 参数和 KeyboardView 一样，可以互换。拖动旋转视角。
struct Keyboard3DView: NSViewRepresentable {
    let layout: KeyboardLayout
    var colorway: KeyboardColorway
    var light: LightSetting?
    var sideLight: LightSetting?
    var decoration: (Int, KeyboardLayout.Key) -> KeyDecoration
    var onTap: ((Int, KeyboardLayout.Key) -> Void)?
    /// 数值变化时把视角转回默认
    var resetToken = 0

    func makeCoordinator() -> Coordinator { Coordinator(layout: layout) }

    func makeNSView(context: Context) -> SCNView {
        let v = PassthroughSCNView()
        v.backgroundColor = .clear
        v.antialiasingMode = .multisampling4X
        v.scene = context.coordinator.scene
        v.pointOfView = context.coordinator.cameraNode
        v.addGestureRecognizer(NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.clicked(_:))))
        v.addGestureRecognizer(NSPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:))))
        v.setAccessibilityLabel("键盘 3D 模型")
        context.coordinator.view = v
        context.coordinator.startKeyMonitor()
        return v
    }

    func updateNSView(_ v: SCNView, context: Context) {
        let c = context.coordinator
        c.onTap = onTap
        if c.colorway != colorway { c.build(colorway) }
        if c.resetToken != resetToken { c.resetToken = resetToken; c.resetView(animated: true) }
        c.light = light
        c.sideLight = sideLight
        c.applyDecorations(decoration)
        c.updateLights()
    }

    static func dismantleNSView(_ v: SCNView, coordinator: Coordinator) { coordinator.teardown() }

    /// 滚轮交给外层的 ScrollView，不拿来缩放
    final class PassthroughSCNView: SCNView {
        override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
    }

    // MARK: - 场景

    @MainActor
    final class Coordinator: NSObject {
        // 尺寸单位 = 布局单位（1u 键距 37.4 ≈ 19.05 mm）
        static let capH: CGFloat = 15, capLift: CGFloat = 4, travel: CGFloat = 6.5
        static let growW: CGFloat = 10, growD: CGFloat = 7.5
        static let insetSide: CGFloat = 4.2, insetBack: CGFloat = 3, insetFront: CGFloat = 5.5
        static let pad: CGFloat = 20

        let layout: KeyboardLayout
        let scene = SCNScene()
        let cameraNode = SCNNode()
        private let pivot = SCNNode()
        private let root = SCNNode()
        weak var view: SCNView?

        var colorway: KeyboardColorway?
        var resetToken = 0
        var light: LightSetting?
        var sideLight: LightSetting?
        var onTap: ((Int, KeyboardLayout.Key) -> Void)?

        private let simulator: LightSimulator
        private var keyNodes: [SCNNode] = []
        private var capMaterials: [SCNMaterial] = []
        private var legendMaterials: [SCNMaterial] = []
        private var glowMaterials: [SCNMaterial] = []
        private var sideMaterials: [SCNMaterial] = []
        private var decos: [DecoKey?] = []
        private var down: [Bool] = []
        private var physical: Set<UInt8> = []
        private var clicked: Set<Int> = []
        private var monitor: Any?
        private var timer: Timer?
        private var imageCache: [String: NSImage] = [:]
        private var yaw: CGFloat = 0, pitch: CGFloat = 54

        struct DecoKey: Equatable {
            var highlight: KeyDecoration.Highlight
            var sublabel: String?
            var dimmed: Bool
        }

        init(layout: KeyboardLayout) {
            self.layout = layout
            simulator = LightSimulator(layout: layout)
            super.init()
            setupStage()
        }

        private var W: CGFloat { layout.width }
        private var D: CGFloat { layout.height }

        private func setupStage() {
            scene.rootNode.addChildNode(root)
            scene.rootNode.addChildNode(pivot)

            let cam = SCNCamera()
            cam.projectionDirection = .horizontal
            cam.fieldOfView = 26
            cam.zNear = 20
            cam.zFar = 6000
            cameraNode.camera = cam
            cameraNode.position = SCNVector3(0, 0, ((W + Self.pad * 2) * 0.6) / tan(13 * .pi / 180))
            pivot.addChildNode(cameraNode)
            pivot.position = SCNVector3(0, 4, 6)
            resetView(animated: false)

            let sun = SCNLight()
            sun.type = .directional
            sun.intensity = 620
            sun.castsShadow = true
            sun.shadowMode = .deferred
            sun.shadowRadius = 6
            sun.shadowSampleCount = 16
            sun.shadowColor = NSColor.black.withAlphaComponent(0.55)
            sun.orthographicScale = 520
            sun.zFar = 3000
            sun.shadowMapSize = CGSize(width: 2048, height: 2048)
            let sunNode = SCNNode()
            sunNode.light = sun
            sunNode.position = SCNVector3(-300, 900, 500)
            sunNode.look(at: SCNVector3(0, 0, 0))
            scene.rootNode.addChildNode(sunNode)

            let amb = SCNLight()
            amb.type = .ambient
            amb.intensity = 90
            let ambNode = SCNNode()
            ambNode.light = amb
            scene.rootNode.addChildNode(ambNode)

            scene.lightingEnvironment.contents = Self.environmentImage()
            scene.lightingEnvironment.intensity = 0.55
        }

        func resetView(animated: Bool) {
            yaw = 0; pitch = 54
            SCNTransaction.begin()
            SCNTransaction.animationDuration = animated ? 0.35 : 0
            applyView()
            SCNTransaction.commit()
        }

        private func applyView() {
            pivot.eulerAngles = SCNVector3(-pitch * .pi / 180, yaw * .pi / 180, 0)
        }

        // MARK: 建模

        func build(_ cw: KeyboardColorway) {
            colorway = cw
            let p = cw.palette
            root.childNodes.forEach { $0.removeFromParentNode() }
            keyNodes = []; capMaterials = []; legendMaterials = []; glowMaterials = []; sideMaterials = []
            decos = Array(repeating: nil, count: layout.keys.count)
            down = Array(repeating: false, count: layout.keys.count)
            imageCache = [:]

            let cw_ = W + Self.pad * 2, cd = D + Self.pad * 2
            let rimTop: CGFloat = 9, caseBottom: CGFloat = -30

            func pbr(_ color: NSColor, rough: CGFloat, metal: CGFloat = 0) -> SCNMaterial {
                let m = SCNMaterial()
                m.lightingModel = .physicallyBased
                m.diffuse.contents = color
                m.roughness.contents = rough
                m.metalness.contents = metal
                return m
            }
            func box(_ w: CGFloat, _ h: CGFloat, _ l: CGFloat, chamfer: CGFloat, _ m: SCNMaterial, at pos: SCNVector3) -> SCNNode {
                let g = SCNBox(width: w, height: h, length: l, chamferRadius: chamfer)
                g.materials = [m]
                let n = SCNNode(geometry: g)
                n.position = pos
                root.addChildNode(n)
                return n
            }

            // 外壳：上半（围住键帽的边框）+ 底部一圈撞色
            let top = pbr(p.caseTop, rough: 0.42)
            let base = pbr(p.caseBase, rough: 0.35, metal: cw == .y98Yellow ? 0.6 : 0)
            _ = box(cw_, rimTop - caseBottom - 12, cd, chamfer: 7, top, at: SCNVector3(0, (rimTop + caseBottom + 12) / 2 - 0.01, 0))
            _ = box(cw_ + 3, 13, cd + 3, chamfer: 5, base, at: SCNVector3(0, caseBottom + 6.5, 0))
            // 键区下沉：一块略高于外壳顶面之下的定位板，四周留边框
            let plate = pbr(p.plate, rough: 0.7)
            let well = box(W + 16, 1, D + 16, chamfer: 0, plate, at: SCNVector3(0, rimTop - 0.4, 0))
            well.geometry?.firstMaterial?.readsFromDepthBuffer = true
            // 真正的“坑”用一圈边框盖在定位板上方来表现
            let rimH: CGFloat = 5
            for (w, l, x, z) in [(cw_ - 6, (Self.pad - 8), 0.0, -(cd / 2 - (Self.pad - 8) / 2 - 3)),
                                 (cw_ - 6, (Self.pad - 8), 0.0, cd / 2 - (Self.pad - 8) / 2 - 3),
                                 ((Self.pad - 8), cd - 6, -(cw_ / 2 - (Self.pad - 8) / 2 - 3), 0.0),
                                 ((Self.pad - 8), cd - 6, cw_ / 2 - (Self.pad - 8) / 2 - 3, 0.0)] {
                _ = box(w, rimH, l, chamfer: 2, top, at: SCNVector3(x, rimTop + rimH / 2 - 0.5, z))
            }

            // 右上角的小屏
            let glass = pbr(NSColor(white: 0.03, alpha: 1), rough: 0.08)
            _ = box(60, 5, 26, chamfer: 2, glass, at: SCNVector3(683 - W / 2, rimTop + 2.5, 14 - D / 2))

            // 侧灯：左右两条光带
            for sx in [-1.0, 1.0] {
                let m = SCNMaterial()
                m.lightingModel = .constant
                m.diffuse.contents = NSColor.black
                m.emission.contents = NSColor.black
                let n = box(3, 6, cd - 50, chamfer: 1.5, m, at: SCNVector3(sx * (cw_ / 2 + 0.2), -6, 0))
                n.castsShadow = false
                sideMaterials.append(m)
            }

            // 桌面：只接收阴影
            let floor = SCNPlane(width: 4000, height: 4000)
            let fm = SCNMaterial()
            fm.lightingModel = .shadowOnly
            floor.materials = [fm]
            let fn = SCNNode(geometry: floor)
            fn.eulerAngles.x = -.pi / 2
            fn.position.y = caseBottom
            root.addChildNode(fn)

            // 键帽
            for (i, k) in layout.keys.enumerated() {
                let w = k.w + Self.growW, d = k.h + Self.growD
                let accent = KeyboardColorway.isAccent(k)
                let capM = pbr(accent ? p.accentCap : p.alphaCap, rough: 0.58)
                capM.isDoubleSided = true
                let node = SCNNode(geometry: Self.capGeometry(w: w, d: d, h: Self.capH, material: capM))
                node.name = "key:\(i)"
                node.position = SCNVector3(k.x + k.w / 2 - W / 2, rimTop + Self.capLift, k.y + k.h / 2 - D / 2)
                root.addChildNode(node)
                keyNodes.append(node)
                capMaterials.append(capM)

                // 字符
                let lm = SCNMaterial()
                lm.lightingModel = .constant
                lm.diffuse.contents = NSColor.clear
                lm.isDoubleSided = true
                lm.writesToDepthBuffer = false
                let topW = w - Self.insetSide * 2, topD = d - Self.insetBack - Self.insetFront
                let lp: SCNPlane
                let ln: SCNNode
                if p.sideLegends {
                    let slant = sqrt(Self.capH * Self.capH + Self.insetFront * Self.insetFront)
                    lp = SCNPlane(width: topW, height: slant * 0.78)
                    ln = SCNNode(geometry: lp)
                    ln.eulerAngles.x = -atan(Self.insetFront / Self.capH)
                    ln.position = SCNVector3(0, Self.capH / 2 + 0.2, d / 2 - Self.insetFront / 2 + 0.25)
                } else {
                    lp = SCNPlane(width: topW, height: topD)
                    ln = SCNNode(geometry: lp)
                    ln.eulerAngles.x = -.pi / 2
                    ln.position = SCNVector3(0, Self.capH + 0.12, (Self.insetBack - Self.insetFront) / 2)
                }
                lp.materials = [lm]
                ln.castsShadow = false
                node.addChildNode(ln)
                legendMaterials.append(lm)

                // 轴下的灯
                let gm = Self.glowMaterial()
                let gp = SCNPlane(width: w + 16, height: d + 16)
                gp.materials = [gm]
                let gn = SCNNode(geometry: gp)
                gn.eulerAngles.x = -.pi / 2
                gn.position = SCNVector3(node.position.x, rimTop + 0.4, node.position.z)
                gn.castsShadow = false
                root.addChildNode(gn)
                glowMaterials.append(gm)
            }
        }

        private static func glowMaterial() -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = glowImage
            m.multiply.contents = NSColor.white
            m.transparency = 0
            m.blendMode = .add
            m.writesToDepthBuffer = false
            m.isDoubleSided = true
            return m
        }

        private static let glowImage: NSImage = NSImage(size: CGSize(width: 128, height: 128), flipped: false) { r in
            let g = NSGradient(colors: [.white, NSColor(white: 1, alpha: 0.5), NSColor(white: 1, alpha: 0)],
                               atLocations: [0, 0.45, 1], colorSpace: .sRGB)
            let c = CGPoint(x: r.midX, y: r.midY)
            g?.draw(fromCenter: c, radius: 0, toCenter: c, radius: r.width / 2, options: [])
            return true
        }

        private static func environmentImage() -> NSImage {
            NSImage(size: CGSize(width: 256, height: 128), flipped: false) { r in
                NSGradient(colors: [NSColor(white: 0.12, alpha: 1), NSColor(white: 0.45, alpha: 1), NSColor(white: 1, alpha: 1)])?
                    .draw(in: r, angle: 90)
                return true
            }
        }

        /// 上小下大的键帽（四棱台），顶面略靠后，每个面单独的法线
        private static func capGeometry(w: CGFloat, d: CGFloat, h: CGFloat, material: SCNMaterial) -> SCNGeometry {
            let b = [SCNVector3(-w / 2, 0, -d / 2), SCNVector3(w / 2, 0, -d / 2), SCNVector3(w / 2, 0, d / 2), SCNVector3(-w / 2, 0, d / 2)]
            let t = [SCNVector3(-w / 2 + insetSide, h, -d / 2 + insetBack), SCNVector3(w / 2 - insetSide, h, -d / 2 + insetBack),
                     SCNVector3(w / 2 - insetSide, h, d / 2 - insetFront), SCNVector3(-w / 2 + insetSide, h, d / 2 - insetFront)]
            let quads = [[t[3], t[2], t[1], t[0]], [b[3], b[2], t[2], t[3]], [b[2], b[1], t[1], t[2]],
                         [b[1], b[0], t[0], t[1]], [b[0], b[3], t[3], t[0]]]
            var verts: [SCNVector3] = [], normals: [SCNVector3] = [], idx: [Int32] = []
            for q in quads {
                let u = simd_double3(Double(q[1].x - q[0].x), Double(q[1].y - q[0].y), Double(q[1].z - q[0].z))
                let v = simd_double3(Double(q[3].x - q[0].x), Double(q[3].y - q[0].y), Double(q[3].z - q[0].z))
                let n = simd_normalize(simd_cross(u, v))
                let base = Int32(verts.count)
                verts += q
                normals += Array(repeating: SCNVector3(n.x, n.y, n.z), count: 4)
                idx += [base, base + 1, base + 2, base, base + 2, base + 3]
            }
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: normals)],
                                elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
            g.materials = [material]
            return g
        }

        // MARK: 键帽状态

        func applyDecorations(_ decoration: (Int, KeyboardLayout.Key) -> KeyDecoration) {
            guard let cw = colorway else { return }
            let p = cw.palette
            let accentColor = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.12
            for (i, k) in layout.keys.enumerated() {
                let d = decoration(i, k)
                let key = DecoKey(highlight: d.highlight, sublabel: d.sublabel, dimmed: d.dimmed)
                guard decos[i] != key else { continue }
                decos[i] = key
                let isAccent = KeyboardColorway.isAccent(k)
                let baseCap = isAccent ? p.accentCap : p.alphaCap
                var cap = baseCap
                var legend = isAccent ? p.accentLegend : p.alphaLegend
                var emission = NSColor.black
                switch d.highlight {
                case .none: break
                case .selected:
                    cap = baseCap.blended(withFraction: 0.55, of: accentColor) ?? accentColor
                    emission = accentColor.withAlphaComponent(1).blended(withFraction: 0.65, of: .black) ?? .black
                    legend = .white
                case .remapped:
                    cap = baseCap.blended(withFraction: 0.5, of: accentColor) ?? accentColor
                    legend = .white
                case .disabled:
                    cap = baseCap.blended(withFraction: 0.6, of: NSColor(srgbRed: 0.6, green: 0.12, blue: 0.14, alpha: 1)) ?? baseCap
                    legend = NSColor(srgbRed: 1, green: 0.75, blue: 0.75, alpha: 1)
                case .pressed:
                    cap = accentColor
                    legend = .white
                case .tested:
                    cap = baseCap.blended(withFraction: 0.6, of: NSColor(srgbRed: 0.16, green: 0.6, blue: 0.33, alpha: 1)) ?? baseCap
                    legend = .white
                }
                capMaterials[i].diffuse.contents = cap
                capMaterials[i].emission.contents = emission
                let showSub = d.sublabel
                let text = k.name == "(space)" && showSub == nil ? "" : k.displayName
                legendMaterials[i].diffuse.contents = legendImage(text: text, sub: showSub,
                                                                  units: CGSize(width: k.w + Self.growW - Self.insetSide * 2,
                                                                                height: p.sideLegends ? 12.5 : k.h + Self.growD - Self.insetBack - Self.insetFront),
                                                                  color: legend.withAlphaComponent(d.dimmed ? 0.35 : 1))
            }
            SCNTransaction.commit()
            refreshPressed()
        }

        private func legendImage(text: String, sub: String?, units: CGSize, color: NSColor) -> NSImage {
            let c = color.usingColorSpace(.sRGB) ?? color
            let cacheKey = "\(text)|\(sub ?? "")|\(Int(units.width))x\(Int(units.height))|\(c.redComponent),\(c.greenComponent),\(c.blueComponent),\(c.alphaComponent)"
            if let img = imageCache[cacheKey] { return img }
            let scale: CGFloat = 8
            let size = CGSize(width: units.width * scale, height: units.height * scale)
            let img = NSImage(size: size, flipped: false) { rect in
                func draw(_ s: String, maxH: CGFloat, centerY: CGFloat, weight: NSFont.Weight, color: NSColor) {
                    guard !s.isEmpty else { return }
                    var fs = maxH
                    var attr: [NSAttributedString.Key: Any] = [:]
                    var sz = CGSize.zero
                    for _ in 0..<6 {
                        attr = [.font: NSFont.systemFont(ofSize: fs, weight: weight), .foregroundColor: color]
                        sz = (s as NSString).size(withAttributes: attr)
                        if sz.width <= rect.width * 0.92 { break }
                        fs *= 0.85
                    }
                    (s as NSString).draw(at: CGPoint(x: (rect.width - sz.width) / 2, y: centerY - sz.height / 2), withAttributes: attr)
                }
                if let sub, !sub.isEmpty {
                    draw(text, maxH: rect.height * 0.3, centerY: rect.height * 0.72, weight: .medium, color: color.withAlphaComponent(color.alphaComponent * 0.7))
                    draw(sub, maxH: rect.height * 0.36, centerY: rect.height * 0.3, weight: .bold, color: color)
                } else {
                    draw(text, maxH: rect.height * (text.count > 1 ? 0.36 : 0.52), centerY: rect.height / 2, weight: .semibold, color: color)
                }
                return true
            }
            imageCache[cacheKey] = img
            return img
        }

        /// 按下 = 真实按键、页面标记为按下、或者刚用鼠标点了它
        private func refreshPressed() {
            for (i, k) in layout.keys.enumerated() {
                let want = decos[i]?.highlight == .pressed || (k.hid != 0 && physical.contains(k.hid)) || clicked.contains(i)
                guard want != down[i] else { continue }
                down[i] = want
                SCNTransaction.begin()
                SCNTransaction.animationDuration = want ? 0.04 : 0.09
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: want ? .easeIn : .easeOut)
                keyNodes[i].position.y = 9 + Self.capLift - (want ? Self.travel : 0)
                SCNTransaction.commit()
            }
        }

        // MARK: 灯光

        private var animating: Bool {
            (light?.mode ?? 0) > 1 || (light?.mode == 1 && light?.rainbow == true) || (sideLight?.mode ?? 0) > 1
        }

        func updateLights() {
            tick()
            if animating, timer == nil {
                let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.tick() }
                }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            } else if !animating {
                timer?.invalidate(); timer = nil
            }
        }

        private func tick() {
            guard let cw = colorway, view?.window != nil || timer == nil else { return }
            let t = Date.timeIntervalSinceReferenceDate
            let p = cw.palette
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            let colors = light.map { simulator.colors($0, t: t) }
            for i in glowMaterials.indices {
                if let c = colors?[i], c.w > 0.02 {
                    glowMaterials[i].multiply.contents = NSColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: 1)
                    glowMaterials[i].transparency = c.w
                    if p.sideLegends, decos[i]?.highlight == KeyDecoration.Highlight.none {
                        // 侧刻透光：字符被灯色点亮
                        legendMaterials[i].multiply.contents = NSColor(srgbRed: 0.25 + 0.75 * c.x, green: 0.25 + 0.75 * c.y, blue: 0.25 + 0.75 * c.z, alpha: 1)
                    } else {
                        legendMaterials[i].multiply.contents = NSColor.white
                    }
                } else {
                    glowMaterials[i].transparency = 0
                    legendMaterials[i].multiply.contents = NSColor.white
                }
            }
            let s = sideLight.map { LightSimulator.side($0, t: t) }
            for m in sideMaterials {
                if let s, s.w > 0.01 {
                    m.emission.contents = NSColor(srgbRed: s.x * s.w, green: s.y * s.w, blue: s.z * s.w, alpha: 1)
                } else {
                    m.emission.contents = NSColor(white: 0.08, alpha: 1)
                }
            }
            SCNTransaction.commit()
        }

        // MARK: 输入

        func startKeyMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let hid = MacKeyCodes.hid[event.keyCode] else { return }
                    switch event.type {
                    case .keyDown: self.physical.insert(hid)
                    case .keyUp: self.physical.remove(hid)
                    case .flagsChanged:
                        if self.physical.contains(hid) { self.physical.remove(hid) } else { self.physical.insert(hid) }
                    default: break
                    }
                    self.refreshPressed()
                }
                return event
            }
        }

        func teardown() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            timer?.invalidate(); timer = nil
        }

        @objc func clicked(_ g: NSClickGestureRecognizer) {
            guard let view else { return }
            let hits = view.hitTest(g.location(in: view), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
            for h in hits {
                var n: SCNNode? = h.node
                while let cur = n, cur.name?.hasPrefix("key:") != true { n = cur.parent }
                guard let name = n?.name, let i = Int(name.dropFirst(4)) else { continue }
                clicked.insert(i)
                refreshPressed()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
                    self?.clicked.remove(i)
                    self?.refreshPressed()
                }
                onTap?(i, layout.keys[i])
                return
            }
        }

        @objc func panned(_ g: NSPanGestureRecognizer) {
            let d = g.translation(in: view)
            g.setTranslation(.zero, in: view)
            yaw = max(-50, min(50, yaw - d.x * 0.25))
            pitch = max(18, min(88, pitch + d.y * 0.25))
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            applyView()
            SCNTransaction.commit()
        }
    }
}

/// 按设置显示 3D 或平面键盘，并提供配色菜单。各页面统一用这个。
struct KeyboardDisplay: View {
    @Environment(KeyboardStore.self) private var store
    @AppStorage("keyboard3D") private var use3D = true
    @State private var resetToken = 0

    let layout: KeyboardLayout
    var light: LightSetting?
    var sideLight: LightSetting?
    var decoration: (Int, KeyboardLayout.Key) -> KeyDecoration
    var onTap: ((Int, KeyboardLayout.Key) -> Void)?

    init(layout: KeyboardLayout, light: LightSetting? = nil, sideLight: LightSetting? = nil,
         decoration: @escaping (Int, KeyboardLayout.Key) -> KeyDecoration = { _, _ in KeyDecoration() },
         onTap: ((Int, KeyboardLayout.Key) -> Void)? = nil) {
        self.layout = layout
        self.light = light
        self.sideLight = sideLight
        self.decoration = decoration
        self.onTap = onTap
    }

    var body: some View {
        Group {
            if use3D {
                // 用可伸缩的占位视图决定尺寸，再把 SCNView 盖上去：
                // SCNView 没有固有尺寸，直接加 aspectRatio 在某些布局下会算出超高的理想高度，把整个窗口撑开
                Color.clear
                    .aspectRatio(2.55, contentMode: .fit)
                    .overlay {
                        Keyboard3DView(layout: layout, colorway: store.colorway, light: light, sideLight: sideLight,
                                       decoration: decoration, onTap: onTap, resetToken: resetToken)
                    }
            } else {
                KeyboardView(layout: layout, light: light, sideLight: sideLight, decoration: decoration, onTap: onTap)
            }
        }
        .overlay(alignment: .topTrailing) {
            Menu {
                Picker("配色", selection: Binding(get: { store.colorway }, set: { store.colorway = $0 })) {
                    ForEach(KeyboardColorway.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("3D 模型", isOn: $use3D)
                if use3D { Button("重置视角") { resetToken += 1 } }
            } label: {
                Image(systemName: "paintpalette")
                    .foregroundStyle(.white.opacity(0.75))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .offset(x: 14, y: -14)
            .help("键盘外观：配色、3D / 平面")
        }
    }
}
