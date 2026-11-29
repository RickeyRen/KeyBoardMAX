// 生成 App 图标：swift tools/make_icon.swift <输出目录>
import AppKit
import CoreImage

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// macOS 图标网格：主体 824×824，居中
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: NSColor.black.withAlphaComponent(0.45).cgColor)
NSColor.black.setFill(); bodyPath.fill()
ctx.restoreGState()
bodyPath.addClip()
NSGradient(colors: [NSColor(white: 0.20, alpha: 1), NSColor(white: 0.06, alpha: 1)])!.draw(in: body, angle: -90)

// RGB 底光：先画到单独的图里，再高斯模糊后叠上来
let glowImg = NSImage(size: NSSize(width: size, height: size))
glowImg.lockFocus()
let colors = [NSColor.systemPink, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink]
NSGradient(colors: colors)!.draw(in: NSBezierPath(roundedRect: CGRect(x: 250, y: 255, width: 524, height: 450), xRadius: 100, yRadius: 100), angle: 0)
glowImg.unlockFocus()
let ci = CIImage(data: glowImg.tiffRepresentation!)!
let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: 38).cropped(to: ci.extent)
let ciCtx = CIContext()
let glowCG = ciCtx.createCGImage(blurred, from: ci.extent)!
ctx.saveGState()
ctx.setAlpha(0.95)
ctx.draw(glowCG, in: CGRect(x: 0, y: 0, width: size, height: size))
ctx.draw(glowCG, in: CGRect(x: 0, y: 0, width: size, height: size))
ctx.restoreGState()

// 键帽侧面
let cap = CGRect(x: 262, y: 282, width: 500, height: 450)
NSColor(white: 0.13, alpha: 1).setFill()
NSBezierPath(roundedRect: cap, xRadius: 80, yRadius: 80).fill()
// 键帽顶面
let top = CGRect(x: 312, y: 352, width: 400, height: 350)
let topPath = NSBezierPath(roundedRect: top, xRadius: 60, yRadius: 60)
NSGradient(colors: [NSColor(white: 0.34, alpha: 1), NSColor(white: 0.22, alpha: 1)])!.draw(in: topPath, angle: -90)
NSColor.white.withAlphaComponent(0.08).setStroke(); topPath.lineWidth = 4; topPath.stroke()

// 字符：带彩虹渐变的“斧”
let font = NSFont(name: "PingFangSC-Semibold", size: 250) ?? NSFont.boldSystemFont(ofSize: 250)
let str = NSAttributedString(string: "斧", attributes: [.font: font])
let line = CTLineCreateWithAttributedString(str)
let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
ctx.saveGState()
ctx.textPosition = CGPoint(x: top.midX - bounds.width / 2 - bounds.minX, y: top.midY - bounds.height / 2 - bounds.minY)
ctx.setTextDrawingMode(.clip)
CTLineDraw(line, ctx)
NSGradient(colors: [NSColor(red: 1, green: 0.55, blue: 0.75, alpha: 1), NSColor(red: 1, green: 0.85, blue: 0.5, alpha: 1),
                    NSColor(red: 0.55, green: 0.95, blue: 0.85, alpha: 1), NSColor(red: 0.6, green: 0.7, blue: 1, alpha: 1)])!
    .draw(in: top, angle: -30)
ctx.restoreGState()
img.unlockFocus()

let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: out + "/icon_1024.png"))
print("ok")
