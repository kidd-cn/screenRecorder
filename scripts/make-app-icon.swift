// 蜂鸟录屏 App 图标生成器：macOS 风格圆角矩形（绿色渐变）+ SF Symbol 蜂鸟剪影
// + 录制红点。输出到指定目录（iconset 布局），随后 iconutil -c icns 打包。
// 用法：swift scripts/make-app-icon.swift <输出目录>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let canvas: CGFloat = 1024

func render(scale: CGFloat) -> NSImage {
    let size = NSSize(width: canvas * scale, height: canvas * scale)
    let img = NSImage(size: size)
    img.lockFocus()
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: canvas * scale / 1024, y: canvas * scale / 1024)

    // 圆角矩形（Big Sur 图标网格：824×824 @ (100,100)，圆角 185）
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
    ctx.saveGState()
    ctx.addPath(path.cgPath)
    ctx.clip()
    // 绿色渐变（顶亮绿 → 底深绿；与时间线 UI 的 systemGreen 家族一致）
    let gradient = NSGradient(starting: NSColor(red: 0.05, green: 0.42, blue: 0.28, alpha: 1),
                              ending: NSColor(red: 0.34, green: 0.86, blue: 0.60, alpha: 1))!
    gradient.draw(in: rect, angle: 90)
    ctx.restoreGState()

    // 取景框四角括号（白色——「屏幕录制/捕获」主语义元素；框区 190…834，臂长 130，
    // 描边 26）
    let frameMin: CGFloat = 190, frameMax: CGFloat = 834
    let arm: CGFloat = 130, stroke: CGFloat = 26
    NSColor.white.setFill()
    func bracketArm(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        NSBezierPath(rect: CGRect(x: x, y: y, width: width, height: height)).fill()
    }
    // 左上 / 右上 / 左下 / 右下（NSImage 坐标 y 向上）
    bracketArm(x: frameMin, y: frameMax - stroke, width: arm, height: stroke)
    bracketArm(x: frameMin, y: frameMax - arm, width: stroke, height: arm)
    bracketArm(x: frameMax - arm, y: frameMax - stroke, width: arm, height: stroke)
    bracketArm(x: frameMax - stroke, y: frameMax - arm, width: stroke, height: arm)
    bracketArm(x: frameMin, y: frameMin, width: arm, height: stroke)
    bracketArm(x: frameMin, y: frameMin, width: stroke, height: arm)
    bracketArm(x: frameMax - arm, y: frameMin, width: arm, height: stroke)
    bracketArm(x: frameMax - stroke, y: frameMin, width: stroke, height: arm)

    // 蜂鸟剪影（SF Symbol bird.fill 遮罩合成白色——palette/模板着色在脚本上下文
    // 不生效，destinationIn 百试百灵；居中，略小于框区）
    let bird = NSImage(systemSymbolName: "bird.fill", accessibilityDescription: nil)!
        .withSymbolConfiguration(.init(pointSize: 380, weight: .medium))!
    let birdSize = bird.size
    let birdMask = NSImage(size: birdSize)
    birdMask.lockFocus()
    bird.draw(in: CGRect(origin: .zero, size: birdSize))
    birdMask.unlockFocus()
    let birdWhite = NSImage(size: birdSize)
    birdWhite.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: birdSize).fill()
    birdMask.draw(in: CGRect(origin: .zero, size: birdSize), from: .zero,
                  operation: .destinationIn, fraction: 1)
    birdWhite.unlockFocus()
    let birdHeight: CGFloat = 400
    let birdWidth = birdHeight * birdSize.width / birdSize.height
    let birdRect = CGRect(x: (1024 - birdWidth) / 2, y: (1024 - birdHeight) / 2 - 10,
                          width: birdWidth, height: birdHeight)
    birdWhite.draw(in: birdRect, from: .zero, operation: .sourceOver, fraction: 1)

    // 录制红点（右上括号臂旁：红心即「REC」）
    let dotCenter = CGPoint(x: 762, y: 758)
    let dotRadius: CGFloat = 52
    NSColor(red: 1.0, green: 0.28, blue: 0.30, alpha: 1).setFill()
    NSBezierPath(ovalIn: CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius,
                                width: dotRadius * 2, height: dotRadius * 2)).fill()

    img.unlockFocus()
    return img
}

// iconset 全尺寸（16–1024 + @2x）
let sizes: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in sizes {
    let image = render(scale: CGFloat(px) / canvas)
    let tiff = image.tiffRepresentation!
    let rep = NSBitmapImageRep(data: tiff)!
    let png = rep.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: (outDir as NSString).appendingPathComponent(name)))
    print("写 \(name) \(px)px")
}
