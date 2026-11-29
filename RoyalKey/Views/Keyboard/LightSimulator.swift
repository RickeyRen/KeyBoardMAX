import Foundation

/// 在屏幕上近似模拟键盘固件的灯效，给预览用。
/// 只求“看起来像”，不追求和固件逐帧一致。
struct LightSimulator {
    struct KeyPoint {
        let x: Double   // 0...1，键中心在整把键盘上的横向位置
        let y: Double   // 0...1
        let order: Int  // 按行从左到右的顺序，蛇形等效果用
    }

    let points: [KeyPoint]

    init(layout: KeyboardLayout) {
        let w = layout.width, h = layout.height
        let sorted = layout.keys.indices.sorted {
            let a = layout.keys[$0], b = layout.keys[$1]
            return abs(a.y - b.y) > 10 ? a.y < b.y : a.x < b.x
        }
        var order = [Int](repeating: 0, count: layout.keys.count)
        for (i, k) in sorted.enumerated() { order[k] = i }
        points = layout.keys.enumerated().map { i, k in
            KeyPoint(x: (k.x + k.w / 2) / w, y: (k.y + k.h / 2) / h, order: order[i])
        }
    }

    /// 返回每个键的颜色 (r,g,b) 0...1，以及强度 0...1。nil 表示不亮。
    func colors(_ s: LightSetting, t: Double) -> [SIMD4<Double>] {
        guard s.mode != 0 else { return Array(repeating: .zero, count: points.count) }
        let sf = 0.35 + Double(s.speed) * 0.35
        let master = s.brightness == 0 ? 0.12 : 0.25 + 0.75 * Double(s.brightness) / 4
        let base = SIMD3(Double(s.color.r), Double(s.color.g), Double(s.color.b)) / 255
        let n = Double(points.count)

        func rainbow(_ h: Double) -> SIMD3<Double> { hsv(h, 1, 1) }
        func pick(_ hue: Double) -> SIMD3<Double> { s.rainbow ? rainbow(hue) : base }
        func pulseKey(period: Double, salt: Double) -> (index: Int, age: Double) {
            let slot = floor(t * sf / period)
            let idx = Int(noise(slot + salt) * n) % points.count
            return (idx, (t * sf / period - slot) * period)
        }

        return points.enumerated().map { i, p in
            var c = base
            var k = 1.0
            let seed = noise(Double(i) * 7.13)
            switch s.mode {
            case 1: // 常亮
                c = pick(p.x)
            case 2: // 呼吸
                k = 0.08 + 0.92 * (0.5 - 0.5 * cos(t * sf * 2.2))
                c = pick(floor(t * sf * 2.2 / (2 * .pi)) * 0.17)
            case 3: // 霓虹：整体变色
                c = rainbow(t * 0.08 * sf)
            case 4: // 波浪
                let ph = [p.x, 1 - p.x, p.y, 1 - p.y][Int(min(s.option, 3))]
                if s.rainbow { c = rainbow(ph - t * 0.25 * sf) }
                else { k = 0.15 + 0.85 * (0.5 + 0.5 * sin(2 * .pi * (ph * 1.4 - t * 0.45 * sf))) }
            case 5: // 涟漪
                let (idx, age) = pulseKey(period: 1.1, salt: 1)
                let d = dist(p, points[idx])
                let r = age * 0.55
                k = 0.04 + exp(-abs(d - r) * 22) * max(0, 1 - age / 1.1)
                c = pick(d + t * 0.1)
            case 6: // 雨滴
                k = pow(max(0, sin(t * sf * 1.7 + seed * 40)), 18)
                c = pick(seed)
            case 7: // 蛇形
                let head = (t * sf * 18).truncatingRemainder(dividingBy: n)
                var behind = head - Double(p.order)
                if behind < 0 { behind += n }
                k = behind < 9 ? 1 - behind / 9 : 0.03
                c = pick(Double(p.order) / n)
            case 8, 19: // 按键亮起 / 按键熄灭（预览里用随机“按键”代替）
                var hit = 0.0
                for j in 0..<3 {
                    let (idx, age) = pulseKey(period: 0.45, salt: Double(j) * 3.3)
                    if idx == i { hit = max(hit, max(0, 1 - age / 0.9)) }
                }
                k = s.mode == 8 ? max(0.03, hit) : 1 - hit * 0.97
                c = pick(seed)
            case 9: // 汇聚
                let d = dist(p, KeyPoint(x: 0.5, y: 0.5, order: 0))
                k = 0.1 + 0.9 * pow(0.5 + 0.5 * sin(2 * .pi * (d * 2.2 + t * 0.5 * sf)), 2)
                c = pick(d * 1.5 - t * 0.1)
            case 10: // 正弦波
                k = 0.1 + 0.9 * (0.5 + 0.5 * sin(2 * .pi * (p.x * 2 - t * 0.4 * sf) + p.y * .pi * 1.5))
                c = pick(p.x - t * 0.05)
            case 11: // 万花筒
                let a = atan2(p.y - 0.5, (p.x - 0.5) * 3) / (2 * .pi)
                let d = dist(p, KeyPoint(x: 0.5, y: 0.5, order: 0))
                let dir = s.option == 0 ? -1.0 : 1.0
                c = rainbow(a + d * dir * 2 + t * 0.15 * sf)
            case 12, 14: // 线波 / 激光
                var pos = (t * 0.32 * sf).truncatingRemainder(dividingBy: 1.3) - 0.15
                if s.mode == 12 && s.option == 1 { pos = 1 - pos }
                let width = s.mode == 14 ? 45.0 : 14.0
                k = 0.03 + exp(-abs(p.x - pos) * width)
                c = pick(pos)
            case 15: // 环形波
                let a = atan2(p.y - 0.5, (p.x - 0.5) * 3)
                let dir = s.option == 0 ? 1.0 : -1.0
                k = 0.08 + 0.92 * pow(0.5 + 0.5 * cos(a + dir * t * sf * 2.4), 3)
                c = pick(a / (2 * .pi) + t * 0.05)
            case 16: // 炫彩
                c = rainbow(seed + floor(t * sf * 1.4 + seed * 3) * 0.37)
                k = 0.55 + 0.45 * sin(t * sf * 3 + seed * 20)
            case 17: // 下雨
                let col = floor(p.x * 22)
                let drop = (t * 0.55 * sf + noise(col * 3.1)).truncatingRemainder(dividingBy: 1.4) - 0.2
                let gap = drop - p.y
                k = gap >= 0 && gap < 0.45 ? 1 - gap / 0.45 : 0.03
                c = pick(col / 22)
            case 18: // 流星
                let pos = (t * 0.4 * sf).truncatingRemainder(dividingBy: 1.6) - 0.3
                let v = (p.x + p.y * 0.35) - pos
                k = v <= 0 && v > -0.35 ? 1 + v / 0.35 : (v > 0 && v < 0.03 ? 1 : 0.03)
                c = pick(p.x)
            case 23: // 列车
                let f = (p.x * 3.5 - t * 0.5 * sf).truncatingRemainder(dividingBy: 1)
                k = (f < 0 ? f + 1 : f) > 0.55 ? 1 : 0.06
                c = pick(floor(p.x * 3.5 - t * 0.5 * sf) * 0.21)
            case 24: // 烟花
                k = 0.02
                for j in 0..<2 {
                    let (idx, age) = pulseKey(period: 1.3, salt: 10 + Double(j) * 5)
                    let r = age * 0.42
                    let d = dist(p, points[idx])
                    let ring = exp(-abs(d - r) * 25) * max(0, 1 - age / 1.3)
                    if ring > k { k = ring; c = pick(noise(Double(idx))) }
                }
            default:
                c = base
            }
            k = min(1, max(0, k)) * master
            return SIMD4(c.x, c.y, c.z, k)
        }
    }

    /// 侧灯只有 关 / 常亮 / 呼吸 / 霓虹
    static func side(_ s: LightSetting, t: Double) -> SIMD4<Double> {
        let master = s.brightness == 0 ? 0.12 : 0.25 + 0.75 * Double(s.brightness) / 4
        let sf = 0.35 + Double(s.speed) * 0.35
        var c = SIMD3(Double(s.color.r), Double(s.color.g), Double(s.color.b)) / 255
        if s.rainbow { c = hsv(t * 0.1, 1, 1) }
        switch s.mode {
        case 0: return .zero
        case 2: return SIMD4(c, master * (0.08 + 0.92 * (0.5 - 0.5 * cos(t * sf * 2.2))))
        case 3: return SIMD4(hsv(t * 0.08 * sf, 1, 1), master)
        default: return SIMD4(c, master)
        }
    }

    private func dist(_ a: KeyPoint, _ b: KeyPoint) -> Double {
        let dx = (a.x - b.x) * 3, dy = a.y - b.y   // 键盘是长条形，横向按 3 倍算
        return (dx * dx + dy * dy).squareRoot() / 1.6
    }
}

func noise(_ x: Double) -> Double {
    let v = sin(x * 127.1 + 311.7) * 43758.5453
    return v - floor(v)
}

func hsv(_ h: Double, _ s: Double, _ v: Double) -> SIMD3<Double> {
    var hh = h.truncatingRemainder(dividingBy: 1)
    if hh < 0 { hh += 1 }
    let i = floor(hh * 6), f = hh * 6 - i
    let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
    switch Int(i) % 6 {
    case 0: return SIMD3(v, t, p)
    case 1: return SIMD3(q, v, p)
    case 2: return SIMD3(p, v, t)
    case 3: return SIMD3(p, q, v)
    case 4: return SIMD3(t, p, v)
    default: return SIMD3(v, p, q)
    }
}
