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
        // 尺寸单位 = 布局单位（1u 键距 37.4 ≈ 19.05 mm，1 mm ≈ 1.96）
        static let travel: CGFloat = 6.5
        /// 键帽底边比布局里的键大多少（1u 键在布局里是 28，键帽底边 36，键缝约 1.4）
        static let grow: CGFloat = 7
        /// 键帽顶面相对底边的收缩（Cherry 高度：顶面比底边窄一圈，并略微靠后）
        static let insetSide: CGFloat = 5.4, insetBack: CGFloat = 3.4, insetFront: CGFloat = 6.4
        /// 外壳边框：左右、后、前（按官方尺寸 392 × 143 mm 推算）
        static let padSide: CGFloat = 22, padBack: CGFloat = 19, padFront: CGFloat = 27
        /// 外壳顶面、底面、键帽底边的高度
        static let rimTop: CGFloat = 8, caseBottom: CGFloat = -32, capBase: CGFloat = 8.6
        /// 键盘后部抬高的角度（脚撑）
        static let tiltDeg: CGFloat = 4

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
        private var baseY: [CGFloat] = []
        private var capMaterials: [SCNMaterial] = []
        private var legendMaterials: [SCNMaterial] = []
        private var legendSizes: [CGSize] = []
        private var glowMaterials: [SCNMaterial] = []
        private var sideMaterials: [SCNMaterial] = []
        private var decos: [DecoKey?] = []
        private var down: [Bool] = []
        private var physical: Set<UInt8> = []
        private var clicked: Set<Int> = []
        private var monitor: Any?
        private var timer: Timer?
        /// 键帽字符贴图缓存。存 CGImage（按 1 倍像素画好的位图）：给 SceneKit 的若是 NSImage，每次赋值它都会再按屏幕倍率光栅化一张
        /// 新位图（Retina 下每张约 1 MB），2026-12-02 实测光是键帽字符就占了 100 多 MB、GPU 里还有一份
        private var imageCache: [String: CGImage] = [:]
        private var yaw: CGFloat = 0, pitch: CGFloat = 42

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
            // HDR + 轻微泛光：背光和小屏发亮时更像真的。
            // 没开屏幕空间环境光遮蔽（SSAO）：它在键帽侧面产生条纹噪点，改用键帽根部的顶点颜色压暗
            cam.wantsHDR = true
            cam.wantsExposureAdaptation = false
            cam.bloomIntensity = 0.55
            cam.bloomThreshold = 1.1
            cam.bloomBlurRadius = 6
            cameraNode.camera = cam
            cameraNode.position = SCNVector3(0, 0, ((W + Self.padSide * 2) * 0.54) / tan(13 * .pi / 180))
            pivot.addChildNode(cameraNode)
            pivot.position = SCNVector3(0, 4, 6)
            resetView(animated: false)

            // 主光：左上方的柔光箱，投出柔和阴影
            let sun = SCNLight()
            sun.type = .directional
            sun.intensity = 900
            sun.castsShadow = true
            sun.shadowMode = .deferred
            sun.shadowRadius = 5
            sun.shadowSampleCount = 24
            sun.shadowColor = NSColor.black.withAlphaComponent(0.5)
            sun.orthographicScale = 480
            sun.zFar = 3000
            sun.shadowMapSize = CGSize(width: 4096, height: 4096)
            sun.shadowBias = 8
            let sunNode = SCNNode()
            sunNode.light = sun
            sunNode.position = SCNVector3(-380, 900, 420)
            sunNode.look(at: SCNVector3(0, 0, 0))
            scene.rootNode.addChildNode(sunNode)

            // 补光：右前方，提亮前脸和键帽正面
            let fill = SCNLight()
            fill.type = .directional
            fill.intensity = 260
            let fillNode = SCNNode()
            fillNode.light = fill
            fillNode.position = SCNVector3(500, 260, 900)
            fillNode.look(at: SCNVector3(0, 0, 0))
            scene.rootNode.addChildNode(fillNode)

            scene.lightingEnvironment.contents = Self.environmentImage()
            scene.lightingEnvironment.intensity = 1.1
        }

        func resetView(animated: Bool) {
            yaw = 0; pitch = 42
            // 调试用：-debug3DView "偏航,俯仰" 指定视角，方便和产品图同角度对比
            if let v = UserDefaults.standard.string(forKey: "debug3DView")?.split(separator: ",").compactMap({ Double($0) }), v.count == 2 {
                yaw = v[0]; pitch = v[1]
            }
            SCNTransaction.begin()
            SCNTransaction.animationDuration = animated ? 0.35 : 0
            applyView()
            SCNTransaction.commit()
        }

        private func applyView() {
            pivot.eulerAngles = SCNVector3(-pitch * .pi / 180, yaw * .pi / 180, 0)
        }

        // MARK: 建模

        /// Cherry 高度的分排：每排键帽高度和顶面倾角不同（正 = 顶面朝向用户）
        private static func row(_ k: KeyboardLayout.Key) -> (h: CGFloat, angle: CGFloat) {
            switch k.y {
            case ..<20: (18.6, 8)       // F 区
            case ..<60: (17.2, 6)       // 数字排
            case ..<100: (15.4, 2.5)    // Q 排
            case ..<140: (14.4, 0)      // A 排
            case ..<185: (14.8, -4)     // Z 排
            default: (15.0, -5)         // 底排（Cherry 用 R4）
            }
        }

        func build(_ cw: KeyboardColorway) {
            colorway = cw
            let p = cw.palette
            root.childNodes.forEach { $0.removeFromParentNode() }
            scene.rootNode.childNodes.filter { $0.name == "floor" }.forEach { $0.removeFromParentNode() }
            keyNodes = []; baseY = []; capMaterials = []; legendMaterials = []; legendSizes = []
            glowMaterials = []; sideMaterials = []
            decos = Array(repeating: nil, count: layout.keys.count)
            down = Array(repeating: false, count: layout.keys.count)
            imageCache = [:]

            let rimTop = Self.rimTop, caseBottom = Self.caseBottom
            let caseW = W + Self.padSide * 2, caseD = D + Self.padBack + Self.padFront
            let caseZ = (Self.padFront - Self.padBack) / 2          // 外壳中心相对键区中心的偏移
            let frontZ = caseZ + caseD / 2

            func pbr(_ color: NSColor, rough: CGFloat, metal: CGFloat = 0) -> SCNMaterial {
                let m = SCNMaterial()
                m.lightingModel = .physicallyBased
                m.diffuse.contents = color
                m.roughness.contents = rough
                m.metalness.contents = metal
                return m
            }
            func add(_ g: SCNGeometry, _ m: SCNMaterial, at pos: SCNVector3, euler: SCNVector3 = SCNVector3Zero, parent: SCNNode? = nil) -> SCNNode {
                g.materials = [m]
                let n = SCNNode(geometry: g)
                n.position = pos
                n.eulerAngles = euler
                (parent ?? root).addChildNode(n)
                return n
            }

            // ── 外壳 ──
            // D98 是阳极氧化铝框，Y98 是磨砂外壳
            let shell = cw.isD98 ? pbr(p.caseTop, rough: 0.36, metal: 0.55) : pbr(p.caseTop, rough: 0.5)
            let r: CGFloat = 9
            let outer = Self.roundedRect(CGRect(x: -caseW / 2, y: -caseD / 2, width: caseW, height: caseD), r)
            // 上沿一圈：外轮廓减去键区开口，顶边倒圆
            let open = CGRect(x: -W / 2 - 3, y: -D / 2 - 3 + caseZ, width: W + 6, height: D + 6)   // 路径 y = -z
            let rimH: CGFloat = 7
            let ring = outer.copy() as! NSBezierPath
            ring.append(Self.roundedRect(open, 4).reversed)
            ring.windingRule = .evenOdd
            let rimShape = SCNShape(path: ring, extrusionDepth: rimH)
            rimShape.chamferMode = .front
            rimShape.chamferRadius = 2.6
            rimShape.chamferProfile = Self.roundProfile
            _ = add(rimShape, shell, at: SCNVector3(0, rimTop - rimH / 2, caseZ), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            // 下半实心，底边倒圆
            let bodyH = rimTop - rimH - caseBottom
            let bodyShape = SCNShape(path: outer, extrusionDepth: bodyH)
            bodyShape.chamferMode = .back
            bodyShape.chamferRadius = 2.6
            bodyShape.chamferProfile = Self.roundProfile
            _ = add(bodyShape, shell, at: SCNVector3(0, caseBottom + bodyH / 2, caseZ), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            // 定位板（轴体露出来的那层），在键缝里能看到
            let plate = pbr(p.plate, rough: 0.6)
            _ = add(SCNBox(width: W + 6, height: 1, length: D + 6, chamferRadius: 0), plate, at: SCNVector3(0, rimTop - rimH + 0.6, 0))

            // 前脸：散热槽 + ROYALAXE 字样
            let faceTop = rimTop - rimH - 1.2, faceBottom = caseBottom + 3.5
            let faceH = faceTop - faceBottom
            let engrave = p.caseTop.blended(withFraction: 0.55, of: p.caseTop.brightnessComponent > 0.5 ? .black : .white) ?? .gray
            let faceM = SCNMaterial()
            faceM.lightingModel = .physicallyBased
            faceM.diffuse.contents = Self.frontFaceImage(width: caseW - 30, height: faceH, color: engrave,
                                                           groove: p.caseTop.blended(withFraction: 0.6, of: .black) ?? .black)
            faceM.roughness.contents = 0.6
            faceM.writesToDepthBuffer = false
            let face = add(SCNPlane(width: caseW - 30, height: faceH), faceM,
                           at: SCNVector3(0, (faceTop + faceBottom) / 2, frontZ + 0.12))
            face.castsShadow = false

            // 上沿和前脸之间的分缝
            let seamM = pbr(p.caseTop.blended(withFraction: 0.5, of: .black) ?? .gray, rough: 0.6)
            let seam = add(SCNBox(width: caseW - 44, height: 0.7, length: 0.5, chamferRadius: 0.2), seamM,
                           at: SCNVector3(0, rimTop - rimH, frontZ + 0.05))
            seam.castsShadow = false

            // 四角的转角件（Y98 是撞色的下壳颜色，D98 是深一点的铝件）；前面两个带圆形螺丝孔
            let cornerM = cw.isD98 ? pbr(p.caseTop.blended(withFraction: 0.1, of: .black) ?? p.caseTop, rough: 0.3, metal: 0.65)
                                   : pbr(p.caseBase, rough: 0.42)
            let holeM = pbr(NSColor(white: 0.06, alpha: 1), rough: 0.5)
            let ringM = pbr(NSColor(white: 0.6, alpha: 1), rough: 0.22, metal: 1)
            let cornerH = rimTop - caseBottom - 3.5
            let cornerY = caseBottom + cornerH / 2 + 0.6
            for sx in [-1.0, 1.0] as [CGFloat] {
                for sz in [-1.0, 1.0] as [CGFloat] {
                    let cz = sz > 0 ? frontZ - 8 + 0.7 : caseZ - caseD / 2 + 8 - 0.7
                    _ = add(SCNBox(width: 18, height: cornerH, length: 16, chamferRadius: 4.5), cornerM,
                            at: SCNVector3(sx * (caseW / 2 - 9 + 0.7), cornerY, cz))
                }
                let cx = sx * (caseW / 2 - 9), cy = cornerY
                // D98 前角侧面的斜纹
                if cw.isD98 {
                    let hm = SCNMaterial()
                    hm.lightingModel = .physicallyBased
                    hm.diffuse.contents = Self.hatchImage(color: engrave)
                    hm.roughness.contents = 0.5
                    hm.writesToDepthBuffer = false
                    let hn = add(SCNPlane(width: 11, height: cornerH - 9), hm,
                                 at: SCNVector3(sx * (caseW / 2 + 0.75), cy, frontZ - 8.5),
                                 euler: SCNVector3(0, sx * CGFloat.pi / 2, 0))
                    hn.castsShadow = false
                }
                let rim = SCNTorus(ringRadius: 3.4, pipeRadius: 0.75)
                rim.ringSegmentCount = 40
                _ = add(rim, ringM, at: SCNVector3(cx, cy, frontZ + 0.8), euler: SCNVector3(CGFloat.pi / 2, 0, 0))
                let hole = SCNCylinder(radius: 2.7, height: 0.6)
                _ = add(hole, holeM, at: SCNVector3(cx, cy, frontZ + 0.55), euler: SCNVector3(CGFloat.pi / 2, 0, 0))
                // Y98：两侧是撞色的下壳
                if !cw.isD98 {
                    _ = add(SCNBox(width: 1.2, height: cornerH - 2, length: caseD - 30, chamferRadius: 0.6), cornerM,
                            at: SCNVector3(sx * (caseW / 2 + 0.05), cornerY, caseZ))
                }
            }

            // 侧面：D98 的镂空窗，Y98 是光面
            if cw.isD98 {
                let winM = pbr(p.caseTop.blended(withFraction: 0.55, of: .black) ?? .darkGray, rough: 0.5, metal: 0.3)
                for sx in [-1.0, 1.0] as [CGFloat] {
                    for (i, z) in ([-62, -10, 42] as [CGFloat]).enumerated() {
                        let len: CGFloat = i == 1 ? 30 : 36
                        let n = add(SCNBox(width: 1.2, height: 13, length: len, chamferRadius: 0.6), winM,
                                    at: SCNVector3(sx * (caseW / 2 - 0.4), (rimTop + caseBottom) / 2 - 1, caseZ + z))
                        n.castsShadow = false
                    }
                }
            }

            // 右上角：三模切换拨杆。圆角的拉丝金属底板，中间一条长槽，镀铬的圆弧拨杆倒向一侧，
            // 另一头槽里露出一小块黄色档位标记。实物档位：左 = 有线、中 = 2.4G、右 = 蓝牙；
            // 驱动只在有线模式下工作，所以拨杆画在左边
            let bayX: CGFloat = 683 - W / 2, bayZ: CGFloat = 13 - D / 2
            let bayTop = rimTop + 0.4
            let bayM = pbr(p.caseTop.brightnessComponent > 0.5 ? NSColor(srgbRed: 0.47, green: 0.45, blue: 0.49, alpha: 1)
                                                               : NSColor(white: 0.24, alpha: 1), rough: 0.34, metal: 0.75)
            let bayShape = SCNShape(path: Self.roundedRect(CGRect(x: -28, y: -13.5, width: 56, height: 27), 6), extrusionDepth: 4)
            bayShape.chamferMode = .front
            bayShape.chamferRadius = 1
            bayShape.chamferProfile = Self.roundProfile
            _ = add(bayShape, bayM, at: SCNVector3(bayX, bayTop - 2, bayZ), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            // 长槽：黑色凹槽 + 一圈亮边
            let slotM = pbr(NSColor(white: 0.025, alpha: 1), rough: 0.8)
            _ = add(SCNShape(path: Self.roundedRect(CGRect(x: -19, y: -5, width: 38, height: 10), 3.5), extrusionDepth: 0.3), slotM,
                    at: SCNVector3(bayX, bayTop + 0.02, bayZ), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            let chrome = pbr(NSColor(white: 0.93, alpha: 1), rough: 0.16, metal: 1)
            let lip = Self.roundedRect(CGRect(x: -20.2, y: -6.2, width: 40.4, height: 12.4), 4.4)
            lip.append(Self.roundedRect(CGRect(x: -19, y: -5, width: 38, height: 10), 3.5).reversed)
            lip.windingRule = .evenOdd
            let lipShape = SCNShape(path: lip, extrusionDepth: 0.5)
            lipShape.chamferRadius = 0.2
            _ = add(lipShape, chrome, at: SCNVector3(bayX, bayTop + 0.1, bayZ), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            // 拨杆：横放的胶囊压扁成圆弧面，倒向左侧
            let lever = SCNCapsule(capRadius: 4.3, height: 28)
            lever.radialSegmentCount = 40
            let ln = add(lever, chrome, at: SCNVector3(bayX - 3, bayTop + 2.6, bayZ),
                         euler: SCNVector3(0, 0, CGFloat.pi / 2 + 11 * .pi / 180))
            ln.scale = SCNVector3(1, 1, 1.05)
            // 拨杆根部的转轴
            let axle = SCNCylinder(radius: 1.6, height: 9)
            _ = add(axle, ringM, at: SCNVector3(bayX + 6, bayTop + 0.8, bayZ), euler: SCNVector3(CGFloat.pi / 2, 0, 0))
            // 黄色档位标记
            let tagM = SCNMaterial()
            tagM.lightingModel = .physicallyBased
            tagM.diffuse.contents = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.2, alpha: 1)
            tagM.emission.contents = NSColor(srgbRed: 0.35, green: 0.26, blue: 0.04, alpha: 1)
            tagM.roughness.contents = 0.4
            _ = add(SCNBox(width: 4.5, height: 1.2, length: 7, chamferRadius: 0.5), tagM, at: SCNVector3(bayX + 13.5, bayTop + 0.5, bayZ))

            // 后边框上的指示灯：三个小灯窗和小字
            let ledM = SCNMaterial()
            ledM.lightingModel = .physicallyBased
            ledM.diffuse.contents = Self.ledStripImage(color: engrave)
            ledM.roughness.contents = 0.6
            ledM.writesToDepthBuffer = false
            let ledW: CGFloat = 150
            let led = add(SCNPlane(width: ledW, height: 6), ledM,
                          at: SCNVector3(714 - W / 2 - ledW / 2, rimTop + 0.04, -D / 2 - 7.2), euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
            led.castsShadow = false

            // 侧灯：左右下沿两条光带
            for sx in [-1.0, 1.0] as [CGFloat] {
                let m = SCNMaterial()
                m.lightingModel = .constant
                m.diffuse.contents = NSColor.black
                m.emission.contents = NSColor.black
                let n = add(SCNBox(width: 1.4, height: 3, length: caseD - 70, chamferRadius: 0.7), m,
                            at: SCNVector3(sx * (caseW / 2 - 0.2), caseBottom + 5, caseZ))
                n.castsShadow = false
                sideMaterials.append(m)
            }

            // ── 键帽 ──
            for (i, k) in layout.keys.enumerated() {
                let w = k.w + Self.grow, d = k.h + Self.grow
                let (h, angle) = Self.row(k)
                let accent = KeyboardColorway.isAccent(k)
                let capM = pbr(accent ? p.accentCap : p.alphaCap, rough: 0.68)
                let mesh = Self.capMesh(w: w, d: d, h: h, angle: angle)
                let y0 = Self.capBase
                let node = add(mesh.cap, capM, at: SCNVector3(k.x + k.w / 2 - W / 2, y0, k.y + k.h / 2 - D / 2))
                node.name = "key:\(i)"
                keyNodes.append(node)
                baseY.append(y0)
                capMaterials.append(capM)

                // 字符：贴在顶面曲面上的一层（和顶面同形，抬高一点点）
                let lm = SCNMaterial()
                lm.lightingModel = p.sideLegends ? .constant : .physicallyBased
                lm.roughness.contents = 0.68
                lm.diffuse.contents = NSColor.clear
                lm.writesToDepthBuffer = false
                lm.transparencyMode = .aOne
                let ln = add(mesh.top, lm, at: SCNVector3Zero, parent: node)
                ln.castsShadow = false
                ln.renderingOrder = 5
                legendMaterials.append(lm)
                legendSizes.append(mesh.topSize)

                // 轴下的灯
                let gm = Self.glowMaterial()
                // 灯在外壳上沿以下，边缘的光会被边框挡住，不会溢到外壳顶面
                let gn = add(SCNPlane(width: w + 18, height: d + 18), gm,
                             at: SCNVector3(node.position.x, rimTop - 0.8, node.position.z),
                             euler: SCNVector3(-CGFloat.pi / 2, 0, 0))
                gn.castsShadow = false
                glowMaterials.append(gm)
            }

            // 后部抬高：绕外壳前下沿旋转，前沿贴着桌面
            let a = Self.tiltDeg * .pi / 180
            let pivotPt = SIMD2<Double>(Double(caseBottom), Double(frontZ))   // (y, z)
            let rotated = SIMD2<Double>(pivotPt.x * cos(a) - pivotPt.y * sin(a), pivotPt.x * sin(a) + pivotPt.y * cos(a))
            root.eulerAngles = SCNVector3(a, 0, 0)
            root.position = SCNVector3(0, pivotPt.x - rotated.x, pivotPt.y - rotated.y)

            // 桌面：只接收阴影
            let floor = SCNPlane(width: 4000, height: 4000)
            let fm = SCNMaterial()
            fm.lightingModel = .shadowOnly
            floor.materials = [fm]
            let fn = SCNNode(geometry: floor)
            fn.name = "floor"
            fn.eulerAngles.x = -.pi / 2
            fn.position.y = caseBottom - 0.2
            scene.rootNode.addChildNode(fn)
        }

        /// 后边框指示灯贴图：Caps Lock、Num Lock、Win 锁三个灯窗（各自在 Del、Ins、拨杆后面）
        private static func ledStripImage(color: NSColor) -> NSImage {
            let s: CGFloat = 10, w: CGFloat = 150, h: CGFloat = 6
            return NSImage(size: CGSize(width: w * s, height: h * s), flipped: true) { r in
                // 灯窗中心相对贴图左边：贴图右边对齐 x = 714
                let x0 = 714 - w
                for (cx, label) in [(577.0 + 14, "Caps Lock"), (614.0 + 14, "Num Lock"), (683.0 - 14, "Win Lock")] as [(CGFloat, String)] {
                    let px = (cx - x0 - 9) * s
                    NSColor(white: 0.08, alpha: 0.85).setFill()
                    NSBezierPath(roundedRect: CGRect(x: px, y: r.midY - 0.8 * s, width: 4 * s, height: 1.6 * s), xRadius: 0.8 * s, yRadius: 0.8 * s).fill()
                    let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 2.1 * s, weight: .medium), .foregroundColor: color]
                    let sz = (label as NSString).size(withAttributes: attr)
                    (label as NSString).draw(at: CGPoint(x: px + 5 * s, y: r.midY - sz.height / 2), withAttributes: attr)
                }
                return true
            }
        }

        /// D98 转角件侧面的斜纹贴图
        private static func hatchImage(color: NSColor) -> NSImage {
            NSImage(size: CGSize(width: 110, height: 200), flipped: true) { r in
                color.setStroke()
                for i in stride(from: -200.0, through: 110, by: 16) {
                    let p = NSBezierPath()
                    p.move(to: CGPoint(x: i, y: r.height)); p.line(to: CGPoint(x: i + r.height, y: 0))
                    p.lineWidth = 6
                    p.stroke()
                }
                return true
            }
        }

        private static let roundProfile: NSBezierPath = {
            let p = NSBezierPath()
            p.move(to: CGPoint(x: 0, y: 1))
            p.appendArc(withCenter: CGPoint(x: 1, y: 1), radius: 1, startAngle: 180, endAngle: 270)
            return p
        }()

        private static func roundedRect(_ r: CGRect, _ radius: CGFloat) -> NSBezierPath {
            let p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
            p.flatness = 0.2
            return p
        }

        private static func glowMaterial() -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .constant
            // 用自发光（强度大于 1）画光晕：开了 HDR，超过泛光阈值的部分会晕开，键缝里的灯才看得出来
            m.diffuse.contents = NSColor.black
            m.emission.contents = glowImage
            m.emission.intensity = 2.4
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

        /// 影棚环境：深色地面、浅灰墙面、顶上两块柔光箱，给键帽和铝框打出柔和的高光
        private static func environmentImage() -> NSImage {
            NSImage(size: CGSize(width: 512, height: 256), flipped: true) { r in
                NSGradient(colors: [NSColor(white: 0.75, alpha: 1), NSColor(white: 0.42, alpha: 1), NSColor(white: 0.1, alpha: 1)],
                           atLocations: [0, 0.48, 1], colorSpace: .sRGB)?.draw(in: r, angle: 90)
                NSColor(white: 1, alpha: 1).setFill()
                NSBezierPath(roundedRect: CGRect(x: 60, y: 22, width: 150, height: 46), xRadius: 14, yRadius: 14).fill()
                NSColor(white: 0.9, alpha: 1).setFill()
                NSBezierPath(roundedRect: CGRect(x: 300, y: 30, width: 120, height: 36), xRadius: 12, yRadius: 12).fill()
                return true
            }
        }

        /// 前脸贴图：左右两组横向散热槽，中间偏右是间隔很大的 ROYALAXE
        private static func frontFaceImage(width: CGFloat, height: CGFloat, color: NSColor, groove: NSColor) -> NSImage {
            let s: CGFloat = 4
            return NSImage(size: CGSize(width: width * s, height: height * s), flipped: true) { r in
                // 散热槽是凹进去的：深色槽底，下沿一道细高光
                groove.setFill()
                let lineH = 1.2 * s, gap = 2.7 * s
                func grooves(x0: CGFloat, x1: CGFloat, count: Int) {
                    let total = CGFloat(count - 1) * gap
                    for i in 0..<count {
                        let y = r.midY - total / 2 + CGFloat(i) * gap - lineH / 2
                        groove.setFill()
                        NSBezierPath(roundedRect: CGRect(x: x0 * r.width, y: y, width: (x1 - x0) * r.width, height: lineH),
                                     xRadius: lineH / 2, yRadius: lineH / 2).fill()
                        NSColor(white: 1, alpha: 0.35).setFill()
                        CGRect(x: x0 * r.width + lineH / 2, y: y + lineH, width: (x1 - x0) * r.width - lineH, height: 0.25 * s).fill()
                    }
                }
                grooves(x0: 0.035, x1: 0.2, count: 5)
                grooves(x0: 0.86, x1: 0.965, count: 3)
                let font = NSFont.systemFont(ofSize: height * s * 0.24, weight: .semibold)
                let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: height * s * 0.36]
                let text = "ROYALAXE" as NSString
                let sz = text.size(withAttributes: attr)
                text.draw(at: CGPoint(x: r.width * 0.5 - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: attr)
                return true
            }
        }

        /// 程序生成的 Cherry 高度键帽：圆角四棱台，顶面是左右高、中间低的柱面凹槽，按排倾斜。
        /// 返回键帽本体、和顶面同形的字符层（带贴图坐标），以及顶面尺寸。
        private static func capMesh(w: CGFloat, d: CGFloat, h: CGFloat, angle: CGFloat)
            -> (cap: SCNGeometry, top: SCNGeometry, topSize: CGSize) {
            let C = 5                                   // 每个圆角的分段
            let bw = Double(w / 2), bd = Double(d / 2), H = Double(h)
            let tw = Double(w / 2 - insetSide), td = Double((d - insetBack - insetFront) / 2)
            let zc = Double((insetBack - insetFront) / 2)
            let tanA = tan(Double(angle) * .pi / 180)
            let dish = min(1.0, 0.035 * Double(w))      // 1u 约 0.5 mm 深
            func ring(_ a: Double, _ b: Double, _ r: Double, z0: Double) -> [SIMD2<Double>] {
                var pts: [SIMD2<Double>] = []
                let r = min(r, a - 0.01, b - 0.01)
                for (cx, cz, s) in [(a - r, b - r, 0.0), (-(a - r), b - r, 90.0), (-(a - r), -(b - r), 180.0), (a - r, -(b - r), 270.0)] {
                    for j in 0...C {
                        let t = (s + 90 * Double(j) / Double(C)) * .pi / 180
                        pts.append(SIMD2(cx + r * cos(t), z0 + cz + r * sin(t)))
                    }
                }
                return pts
            }
            func topY(_ x: Double, _ z: Double, base: Double, dished: Bool) -> Double {
                var y = base - (z - zc) * tanA
                if dished { y -= dish * (1 - min(1, (x / tw) * (x / tw))) }
                return y
            }
            // (半宽, 半深, 圆角, 高度, 是否倾斜, 是否凹)
            let li = 0.55
            let specs: [(Double, Double, Double, Double, Bool, Bool)] = [
                (bw, bd, 2.2, 0, false, false),
                (tw + 0.7, td + 0.7, 3.4, H - 1.6, true, false),
                (tw + 0.25, td + 0.25, 3.5, H - 0.45, true, false),
                (tw - li, td - li, 3.1, H, true, true),
                ((tw - li) * 0.72, (td - li) * 0.72, 2.3, H, true, true),
                ((tw - li) * 0.44, (td - li) * 0.44, 1.4, H, true, true),
                ((tw - li) * 0.18, (td - li) * 0.18, 0.6, H, true, true),
            ]
            var rings: [[SIMD3<Double>]] = []
            for (a, b, r, y, tilt, dished) in specs {
                let z0 = tilt ? zc : 0
                rings.append(ring(a, b, r, z0: z0).map { p in
                    SIMD3(p.x, tilt ? topY(p.x, p.y, base: y, dished: dished) : y, p.y)
                })
            }
            let center = SIMD3(0, topY(0, zc, base: H, dished: true), zc)
            let M = rings[0].count
            let verts: [SIMD3<Double>] = rings.flatMap { $0 } + [center]
            let ci = Int32(verts.count - 1)
            func vi(_ r: Int, _ j: Int) -> Int32 { Int32(r * M + (j % M)) }
            var sideIdx: [Int32] = [], topIdx: [Int32] = []
            let inner = SIMD3(0, 0.4 * H, 0)
            func tri(_ a: Int32, _ b: Int32, _ c: Int32, into list: inout [Int32]) {
                let pa = verts[Int(a)], pb = verts[Int(b)], pc = verts[Int(c)]
                let n = simd_cross(pb - pa, pc - pa)
                let ref = (pa + pb + pc) / 3 - inner
                list += simd_dot(n, ref) >= 0 ? [a, b, c] : [a, c, b]
            }
            for r in 0..<(rings.count - 1) {
                for j in 0..<M {
                    let a = vi(r, j), b = vi(r, j + 1), c = vi(r + 1, j + 1), d = vi(r + 1, j)
                    if r < 3 { tri(a, b, c, into: &sideIdx); tri(a, c, d, into: &sideIdx) }
                    else { tri(a, b, c, into: &topIdx); tri(a, c, d, into: &topIdx) }
                }
            }
            for j in 0..<M { tri(vi(rings.count - 1, j), vi(rings.count - 1, j + 1), ci, into: &topIdx) }
            // 平滑法线（按面积加权）
            var normals = Array(repeating: SIMD3<Double>(0, 0, 0), count: verts.count)
            for list in [sideIdx, topIdx] {
                for t in stride(from: 0, to: list.count, by: 3) {
                    let ia = Int(list[t]), ib = Int(list[t + 1]), ic = Int(list[t + 2])
                    let n = simd_cross(verts[ib] - verts[ia], verts[ic] - verts[ia])
                    normals[ia] += n; normals[ib] += n; normals[ic] += n
                }
            }
            let tex = verts.map { CGPoint(x: ($0.x + tw) / (2 * tw), y: ($0.z - zc + td) / (2 * td)) }
            let vSrc = SCNGeometrySource(vertices: verts.map { SCNVector3($0.x, $0.y, $0.z) })
            let nSrc = SCNGeometrySource(normals: normals.map { let n = simd_normalize($0); return SCNVector3(n.x, n.y, n.z) })
            // 键帽根部压暗：模拟键缝里的环境光遮蔽（比屏幕空间 AO 干净，没有噪点）
            var shade: [Float] = []
            for (i, v) in verts.enumerated() {
                let k: Float = i < M ? 0.55 : (v.y < H - 1 ? 0.92 : 1)
                shade += [k, k, k]
            }
            let cSrc = SCNGeometrySource(data: shade.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color,
                                         vectorCount: verts.count, usesFloatComponents: true, componentsPerVector: 3,
                                         bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let cap = SCNGeometry(sources: [vSrc, nSrc, cSrc],
                                  elements: [SCNGeometryElement(indices: sideIdx + topIdx, primitiveType: .triangles)])
            // 字符层：同样的顶面，沿法线抬高 0.06，避免和键帽打架
            let lifted = verts.enumerated().map { i, v -> SCNVector3 in
                let n = simd_normalize(normals[i]); let p = v + n * 0.06
                return SCNVector3(p.x, p.y, p.z)
            }
            let top = SCNGeometry(sources: [SCNGeometrySource(vertices: lifted), nSrc, SCNGeometrySource(textureCoordinates: tex)],
                                  elements: [SCNGeometryElement(indices: topIdx, primitiveType: .triangles)])
            return (cap, top, CGSize(width: 2 * tw, height: 2 * td))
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
                    // 绿色占大头：粉色 Y98 的红键帽按 6:4 混出来是褐色，看着像出了问题（2026-12-02 截图）
                    cap = baseCap.blended(withFraction: 0.82, of: NSColor(srgbRed: 0.16, green: 0.6, blue: 0.33, alpha: 1)) ?? baseCap
                    legend = .white
                case .celebrate:
                    // 按键测试全部通过的庆祝光波：键帽发亮绿光
                    cap = NSColor(srgbRed: 0.3, green: 0.95, blue: 0.55, alpha: 1)
                    emission = NSColor(srgbRed: 0.12, green: 0.6, blue: 0.3, alpha: 1)
                    legend = .white
                }
                capMaterials[i].diffuse.contents = cap
                capMaterials[i].emission.contents = emission
                let col = legend.withAlphaComponent(d.dimmed ? 0.35 : 1)
                if k.name == "(space)" && d.sublabel == nil {
                    // Y98 空格键印着 “YOU HAVE SLAIN AN ENEMY”；D98 是光面
                    legendMaterials[i].diffuse.contents = p.sideLegends ? NSColor.clear
                        : spaceImage(units: legendSizes[i], color: d.highlight == .none ? p.accentCap : col)
                } else {
                    let y98 = !p.sideLegends
                    legendMaterials[i].diffuse.contents = legendImage(text: k.displayName, sub: d.sublabel, units: legendSizes[i],
                                                                      frontAligned: p.sideLegends,
                                                                      alt: y98 ? Self.shiftLegend[k.name] : nil,
                                                                      lower: y98 ? Self.numpadLegend[k.name] : nil,
                                                                      color: col)
                }
            }
            SCNTransaction.commit()
            refreshPressed()
        }

        /// 顶面字符贴图。Y98 字符在左上角；D98 是透光键帽，字符在顶面靠前、居中
        /// Y98 键帽上的上档符号（印在主字符右边）
        static let shiftLegend: [String: String] = [
            "`": "~", "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
            "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|", ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?",
        ]
        /// Y98 小键盘的副字符（印在左下）
        static let numpadLegend: [String: String] = [
            "num_7": "Home", "num_8": "↑", "num_9": "PgUp", "num_4": "←", "num_6": "→",
            "num_1": "End", "num_2": "↓", "num_3": "PgDn", "num_0": "Ins", "num_.": "Del",
        ]

        /// Y98 空格键的印字：左边一个小方块，右边两行字
        /// 按给定像素尺寸把 NSImage 画成位图（不跟屏幕倍率走）
        private static func rasterize(_ img: NSImage) -> CGImage {
            let w = Int(img.size.width.rounded(.up)), h = Int(img.size.height.rounded(.up))
            let ctx = CGContext(data: nil, width: max(w, 1), height: max(h, 1), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            img.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            return ctx.makeImage()!
        }

        private func spaceImage(units: CGSize, color: NSColor) -> CGImage {
            let c = color.usingColorSpace(.sRGB) ?? color
            let key = "space|\(Int(units.width))|\(c.redComponent),\(c.greenComponent),\(c.blueComponent),\(c.alphaComponent)"
            if let img = imageCache[key] { return img }
            let s: CGFloat = 10
            let img = NSImage(size: CGSize(width: units.width * s, height: units.height * s), flipped: true) { r in
                let u = r.height
                let box = CGRect(x: r.width * 0.07, y: u * 0.3, width: u * 0.4, height: u * 0.4)
                color.withAlphaComponent(color.alphaComponent * 0.55).setFill()
                NSBezierPath(rect: box).fill()
                color.setStroke()
                let frame = NSBezierPath(rect: box.insetBy(dx: -u * 0.04, dy: -u * 0.04)); frame.lineWidth = u * 0.03; frame.stroke()
                let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.3, weight: .heavy), .foregroundColor: color, .kern: u * 0.01]
                let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.15, weight: .bold), .foregroundColor: color]
                ("YOU HAVE SLAIN" as NSString).draw(at: CGPoint(x: box.maxX + u * 0.25, y: u * 0.2), withAttributes: big)
                ("AN ENEMY" as NSString).draw(at: CGPoint(x: box.maxX + u * 0.27, y: u * 0.55), withAttributes: small)
                return true
            }
            let cg = Self.rasterize(img)
            imageCache[key] = cg
            return cg
        }

        private func legendImage(text: String, sub: String?, units: CGSize, frontAligned: Bool,
                                 alt: String? = nil, lower: String? = nil, color: NSColor) -> CGImage {
            let c = color.usingColorSpace(.sRGB) ?? color
            let cacheKey = "\(text)|\(sub ?? "")|\(alt ?? "")|\(lower ?? "")|\(Int(units.width))x\(Int(units.height))|\(frontAligned)|\(c.redComponent),\(c.greenComponent),\(c.blueComponent),\(c.alphaComponent)"
            if let img = imageCache[cacheKey] { return img }
            let scale: CGFloat = 10
            let size = CGSize(width: units.width * scale, height: units.height * scale)
            // flipped：y 向下，对应贴图坐标 v = 0 在键帽后沿
            let img = NSImage(size: size, flipped: true) { rect in
                func fit(_ s: String, maxH: CGFloat, maxW: CGFloat, weight: NSFont.Weight, color: NSColor) -> ([NSAttributedString.Key: Any], CGSize) {
                    var fs = maxH
                    var attr: [NSAttributedString.Key: Any] = [:]
                    var sz = CGSize.zero
                    for _ in 0..<8 {
                        attr = [.font: NSFont.systemFont(ofSize: fs, weight: weight), .foregroundColor: color]
                        sz = (s as NSString).size(withAttributes: attr)
                        if sz.width <= maxW { break }
                        fs *= 0.86
                    }
                    return (attr, sz)
                }
                let u = rect.height    // 顶面深度，约 1u 顶面
                if let sub, !sub.isEmpty {
                    let (a1, s1) = fit(text, maxH: u * 0.26, maxW: rect.width * 0.86, weight: .medium, color: color.withAlphaComponent(color.alphaComponent * 0.7))
                    (text as NSString).draw(at: CGPoint(x: (rect.width - s1.width) / 2, y: u * 0.16), withAttributes: a1)
                    let (a2, s2) = fit(sub, maxH: u * 0.36, maxW: rect.width * 0.86, weight: .bold, color: color)
                    (sub as NSString).draw(at: CGPoint(x: (rect.width - s2.width) / 2, y: u * 0.48), withAttributes: a2)
                } else if !text.isEmpty {
                    let short = text.count <= 2
                    let (attr, sz) = fit(text, maxH: u * (short ? 0.36 : 0.22), maxW: rect.width * 0.8,
                                         weight: frontAligned ? .bold : .semibold, color: color)
                    if frontAligned {
                        (text as NSString).draw(at: CGPoint(x: (rect.width - sz.width) / 2, y: u * 0.86 - sz.height), withAttributes: attr)
                    } else {
                        let origin = CGPoint(x: rect.width * 0.12, y: u * 0.1)
                        (text as NSString).draw(at: origin, withAttributes: attr)
                        if let alt {
                            let (a2, _) = fit(alt, maxH: u * 0.27, maxW: rect.width * 0.4, weight: .medium, color: color.withAlphaComponent(color.alphaComponent * 0.85))
                            (alt as NSString).draw(at: CGPoint(x: origin.x + sz.width + u * 0.1, y: origin.y + u * 0.06), withAttributes: a2)
                        }
                        if let lower {
                            let (a3, s3) = fit(lower, maxH: u * 0.19, maxW: rect.width * 0.8, weight: .medium, color: color.withAlphaComponent(color.alphaComponent * 0.8))
                            (lower as NSString).draw(at: CGPoint(x: rect.width * 0.12, y: u * 0.88 - s3.height), withAttributes: a3)
                        }
                    }
                }
                return true
            }
            let cg = Self.rasterize(img)
            imageCache[cacheKey] = cg
            return cg
        }

        /// 按下 = 真实按键、页面标记为按下、或者刚用鼠标点了它
        private func refreshPressed() {
            for (i, k) in layout.keys.enumerated() {
                let want = decos[i]?.highlight == .pressed || decos[i]?.highlight == .celebrate || (k.hid != 0 && physical.contains(k.hid)) || clicked.contains(i)
                guard want != down[i] else { continue }
                down[i] = want
                SCNTransaction.begin()
                SCNTransaction.animationDuration = want ? 0.04 : 0.09
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: want ? .easeIn : .easeOut)
                keyNodes[i].position.y = baseY[i] - (want ? Self.travel : 0)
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
                    if decos[i]?.highlight == KeyDecoration.Highlight.none {
                        // 灯光透过键帽边缘和键帽本身：键帽染上一点灯色（深色键帽少一点，浅色键帽本来就反光）
                        let k = c.w * (p.sideLegends ? 0.16 : 0.08)
                        capMaterials[i].emission.contents = NSColor(srgbRed: c.x * k, green: c.y * k, blue: c.z * k, alpha: 1)
                    }
                    if p.sideLegends, decos[i]?.highlight == KeyDecoration.Highlight.none {
                        // 侧刻透光：字符被灯色点亮
                        // 透光字符：按灯色发亮（归一到最亮通道，再混一点白，亮度随灯光亮度）
                        let mx = max(c.x, c.y, c.z, 0.001), k = 0.55 + 0.45 * c.w
                        func ch(_ v: Double) -> Double { min(1, (0.25 + 0.75 * v / mx) * k) }
                        legendMaterials[i].multiply.contents = NSColor(srgbRed: ch(c.x), green: ch(c.y), blue: ch(c.z), alpha: 1)
                    } else {
                        legendMaterials[i].multiply.contents = NSColor.white
                    }
                } else {
                    glowMaterials[i].transparency = 0
                    legendMaterials[i].multiply.contents = NSColor.white
                    if decos[i]?.highlight == KeyDecoration.Highlight.none { capMaterials[i].emission.contents = NSColor.black }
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

    /// hero：概览、灯光、按键测试，按设置显示 3D；flat：改键，始终用正上方平视的键位图，字看得清、好点
    enum Style { case hero, flat }

    let layout: KeyboardLayout
    var style: Style
    var light: LightSetting?
    var sideLight: LightSetting?
    var decoration: (Int, KeyboardLayout.Key) -> KeyDecoration
    var onTap: ((Int, KeyboardLayout.Key) -> Void)?

    init(layout: KeyboardLayout, style: Style = .hero, light: LightSetting? = nil, sideLight: LightSetting? = nil,
         decoration: @escaping (Int, KeyboardLayout.Key) -> KeyDecoration = { _, _ in KeyDecoration() },
         onTap: ((Int, KeyboardLayout.Key) -> Void)? = nil) {
        self.layout = layout
        self.style = style
        self.light = light
        self.sideLight = sideLight
        self.decoration = decoration
        self.onTap = onTap
    }

    /// 调试：-debugPreviewLight "模式,R,G,B" 只改预览，不写键盘（截图核对灯光效果用）
    private var previewLight: LightSetting? {
        guard let light, let v = UserDefaults.standard.string(forKey: "debugPreviewLight") else { return light }
        let n = v.split(separator: ",").compactMap { UInt8($0) }
        guard n.count == 4 else { return light }
        var l = light
        l.mode = n[0]; l.color = RGB(r: n[1], g: n[2], b: n[3]); l.rainbow = false; l.brightness = 4
        return l
    }

    /// 没有侧灯的键盘（Y98）不画侧灯
    private var shownSideLight: LightSetting? { store.colorway.hasSideLight ? sideLight : nil }

    var body: some View {
        Group {
            if style == .flat {
                KeyboardView(layout: layout, colorway: store.colorway, light: previewLight, sideLight: shownSideLight,
                             decoration: decoration, onTap: onTap)
            } else if use3D {
                // 用可伸缩的占位视图决定尺寸，再把 SCNView 盖上去：
                // SCNView 没有固有尺寸，直接加 aspectRatio 在某些布局下会算出超高的理想高度，把整个窗口撑开
                Color.clear
                    .aspectRatio(2.55, contentMode: .fit)
                    .overlay {
                        Keyboard3DView(layout: layout, colorway: store.colorway, light: previewLight, sideLight: shownSideLight,
                                       decoration: decoration, onTap: onTap, resetToken: resetToken)
                    }
            } else {
                KeyboardView(layout: layout, colorway: store.colorway, light: previewLight, sideLight: shownSideLight,
                             decoration: decoration, onTap: onTap)
            }
        }
        .overlay(alignment: .top) {
            if store.needsIdentify { identifyBanner }
        }
        .overlay(alignment: .topTrailing) {
            Menu {
                Picker("这把键盘是", selection: Binding(get: { store.colorway }, set: { store.colorway = $0 })) {
                    ForEach(KeyboardColorway.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .disabled(store.busy || store.isFlashing)   // 选配色会往键盘写身份标记，不能和别的写入叠在一起
                Divider()
                if style == .hero {
                    Toggle("3D 模型", isOn: $use3D)
                    if use3D { Button("重置视角") { resetToken += 1 } }
                }
            } label: {
                Image(systemName: "paintpalette")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .offset(x: 21, y: -19)
            .help("这把键盘是哪一把（决定 3D 模型的配色）、3D / 平面")
        }
    }

    /// 旧款主板有三把，刷的是同一份固件，第一次插上时问一下是哪一把，写进键盘后以后自动认出
    private var identifyBanner: some View {
        let choices: [KeyboardColorway] = [.y98Pink, .d98White, .d98Black]
        return HStack(spacing: 10) {
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
            Text("这是哪一把键盘？")
                .font(.callout.weight(.semibold))
            ForEach(choices) { c in
                Button(c.title) { Task { await store.identify(as: c) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.busy)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .help("选一次就会记在键盘里，以后插到任何电脑上都能自动认出来")
        .padding(.top, 8)
    }
}
