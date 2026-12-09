// MiBuds — 生成 app 图标
//
//   swift tools/make-icon.swift [输出目录]
//
// 输出 <目录>/AppIcon-1024.png（1024×1024，透明底）。
// 组件尺寸按 macOS Big Sur 之后的规范：画布 1024，圆角块 824 居中，圆角半径 185.4。
// 造型取自菜单栏与弹窗的既有元素：深色底、电量环、环内的耳机剪影。

import AppKit
import CoreGraphics

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let S: CGFloat = 1024
let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
let plateRadius: CGFloat = 185.4

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                 pixelsWide: Int(S), pixelsHigh: Int(S),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                 isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0),
      let gctx = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("无法创建位图上下文")
}
rep.size = NSSize(width: S, height: S)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = gctx
let cg = gctx.cgContext
cg.setAllowsAntialiasing(true)
cg.setShouldAntialias(true)

let rgb = CGColorSpaceCreateDeviceRGB()
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [r, g, b, a])!
}

// MARK: - 底板

let platePath = CGPath(roundedRect: plate, cornerWidth: plateRadius,
                       cornerHeight: plateRadius, transform: nil)

cg.saveGState()
cg.addPath(platePath)
cg.clip()

// 上浅下深的竖向渐变：与弹窗的深色材质同一基调
let bg = CGGradient(colorsSpace: rgb,
                    colors: [color(0.22, 0.226, 0.25), color(0.075, 0.078, 0.088)] as CFArray,
                    locations: [0, 1])!
cg.drawLinearGradient(bg,
                      start: CGPoint(x: plate.midX, y: plate.maxY),
                      end: CGPoint(x: plate.midX, y: plate.minY),
                      options: [])

// 顶部柔光，避免大面积纯渐变显得平板
let glow = CGGradient(colorsSpace: rgb,
                      colors: [color(1, 1, 1, 0.13), color(1, 1, 1, 0)] as CFArray,
                      locations: [0, 1])!
cg.drawRadialGradient(glow,
                      startCenter: CGPoint(x: plate.midX, y: plate.maxY + 40), startRadius: 0,
                      endCenter: CGPoint(x: plate.midX, y: plate.maxY + 40), endRadius: 620,
                      options: [])

// 底部极淡的暖色反光，暗示耳机的橙色调
let warm = CGGradient(colorsSpace: rgb,
                      colors: [color(1.0, 0.42, 0.10, 0.10), color(1.0, 0.42, 0.10, 0)] as CFArray,
                      locations: [0, 1])!
cg.drawRadialGradient(warm,
                      startCenter: CGPoint(x: plate.midX, y: plate.minY + 60), startRadius: 0,
                      endCenter: CGPoint(x: plate.midX, y: plate.minY + 60), endRadius: 480,
                      options: [])
// 内描边：深色模式下底板与背景同深，靠这圈淡高光维持边界
cg.addPath(platePath)
cg.setStrokeColor(color(1, 1, 1, 0.09))
cg.setLineWidth(2)
cg.strokePath()
cg.restoreGState()

// MARK: - 电量环

let cx: CGFloat = 512
let cy: CGFloat = 512
let ringRadius: CGFloat = 248
let ringWidth: CGFloat = 56

// 底环
let track = CGMutablePath()
track.addArc(center: CGPoint(x: cx, y: cy), radius: ringRadius,
             startAngle: 0, endAngle: .pi * 2, clockwise: false)
cg.addPath(track)
cg.setLineWidth(ringWidth)
cg.setLineCap(.butt)
cg.setStrokeColor(color(1, 1, 1, 0.10))
cg.strokePath()

// 进度弧：自缺口左端顺时针扫过整圈，缺口 88° 居中于底部，
// 与耳机柄的方向呼应，构图左右对称
let gapWidth: CGFloat = 72
let startDeg: CGFloat = 270 - gapWidth / 2
let endDeg: CGFloat = startDeg - (360 - gapWidth)
let arcPath = CGMutablePath()
arcPath.addArc(center: CGPoint(x: cx, y: cy), radius: ringRadius,
               startAngle: startDeg * .pi / 180,
               endAngle: endDeg * .pi / 180, clockwise: true)

cg.saveGState()
cg.addPath(arcPath)
cg.setLineWidth(ringWidth)
cg.setLineCap(.round)
cg.replacePathWithStrokedPath()
cg.clip()
let ringGrad = CGGradient(colorsSpace: rgb,
                          colors: [color(1.0, 0.72, 0.28), color(1.0, 0.36, 0.02)] as CFArray,
                          locations: [0, 1])!
cg.drawLinearGradient(ringGrad,
                      start: CGPoint(x: cx - 260, y: cy + 300),
                      end: CGPoint(x: cx + 200, y: cy - 320),
                      options: [])
cg.restoreGState()

// MARK: - 耳机剪影

/// 单只耳机的连续轮廓：圆润的腔体向下收窄为细柄。
/// 比例取自真机：柄长约等于腔高的 1.8 倍、柄宽约为腔宽的 1/3。
/// 整条边一次走完（柄底半圆 → 柄侧 → 过渡 → 腔体上半椭圆 → 对称回落），
/// 避免两个形状叠加时出现接缝。
func earphone() -> CGPath {
    let p = CGMutablePath()
    let rx: CGFloat = 74, ry: CGFloat = 62   // 腔体：横向略扁的圆盘
    let hw: CGFloat = 26                     // 柄半宽
    let bottom: CGFloat = -202               // 柄底
    let shoulder: CGFloat = -50              // 柄开始向外扩的位置
    let k: CGFloat = 0.5523                  // 半椭圆的三次贝塞尔近似系数

    p.move(to: CGPoint(x: -hw, y: bottom + hw))
    p.addArc(center: CGPoint(x: 0, y: bottom + hw), radius: hw,
             startAngle: .pi, endAngle: .pi * 2, clockwise: false)
    p.addLine(to: CGPoint(x: hw, y: shoulder))
    p.addCurve(to: CGPoint(x: rx, y: 0),
               control1: CGPoint(x: hw + 28, y: shoulder + 36),
               control2: CGPoint(x: rx - 10, y: -34))
    p.addCurve(to: CGPoint(x: 0, y: ry),
               control1: CGPoint(x: rx, y: ry * k),
               control2: CGPoint(x: rx * k, y: ry))
    p.addCurve(to: CGPoint(x: -rx, y: 0),
               control1: CGPoint(x: -rx * k, y: ry),
               control2: CGPoint(x: -rx, y: ry * k))
    p.addCurve(to: CGPoint(x: -hw, y: shoulder),
               control1: CGPoint(x: -rx + 10, y: -34),
               control2: CGPoint(x: -hw - 28, y: shoulder + 36))
    p.closeSubpath()
    return p
}

// 左右对称，各向内倾 5°。剪影带竖向渐变（顶部亮、柄部略暗）以呈现体积，
// 间距留足以免两支的腔体在视觉上粘连。
for side in [CGFloat(-1), CGFloat(1)] {
    cg.saveGState()
    cg.translateBy(x: cx + side * 93, y: cy + 70)
    cg.rotate(by: side * 5 * .pi / 180)
    cg.scaleBy(x: 0.99, y: 0.99)

    cg.saveGState()
    cg.addPath(earphone())
    cg.clip()
    let bodyGrad = CGGradient(colorsSpace: rgb,
                              colors: [color(1, 1, 1, 0.99), color(0.83, 0.845, 0.88, 0.99)] as CFArray,
                              locations: [0, 1])!
    cg.drawLinearGradient(bodyGrad,
                          start: CGPoint(x: 0, y: 68),
                          end: CGPoint(x: 0, y: -268),
                          options: [])

    cg.restoreGState()

    cg.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()

// MARK: - 输出

let path = "\(outDir)/AppIcon-1024.png"
guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("PNG 编码失败")
}
try png.write(to: URL(fileURLWithPath: path))
print("已生成 \(path)")
